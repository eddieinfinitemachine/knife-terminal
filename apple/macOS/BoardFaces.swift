import SwiftUI
import AppKit
import KnifeKit

// ─── The session board's faces: drawn from plain values and closures, nothing live ───
// BoardView builds a BoardItem per tab and hands these views the board's arrangement;
// `--qa board` (QAModes.swift) hands them fixtures. So no TabModel or window controller
// in here: what the QA render shows is what the board draws.

/// One card's worth of the board, from a live tab (BoardView.item) or a fixture.
struct BoardItem: Identifiable, Equatable {
    enum RecapState: Equatable { case none, writing, failed, current, stale }

    var id: Int                     // the tab's
    var emoji: String
    var folder: String? = nil       // whose icon color it takes
    var title: String
    var context: String?
    var agent: String               // "claude" | "codex"
    var section: BoardSection       // live, whatever section the card is held in
    var working = false             // mid-turn: the dot pulses
    var attention = false           // the sidebar's attention flag: the dot's colour
    var unread = false              // finished, not looked at yet ("ready")
    var background: String?         // "2 in background"
    var backgroundHelp: String?
    var recap: String?
    var ask: String?                // what's waiting on you; nil for nothing
    var next: String?               // the recap's next step, "" for nothing left
    var recapState = RecapState.none
    var recapAt: Date?
    var updated: Date?              // the transcript's last write
    var lastAgent: String?          // the agent's last message
    var pendingTool: ChatMessage?   // the tool call a permission prompt is about
    var lastTool: String?           // the last tool line, for "now"
    var excerpt: [ChatMessage] = [] // the last thing you said and everything since (max 6)
    var hasTranscript = true

    /// What the last-exchange area shows. `expanded`: the chevron's choice, nil until it's used:
    /// a card in the waiting section opens on the agent's last message (what you'd answer), the
    /// others closed. `shownIn` is the section the card is drawn in, not its live one, so a card
    /// held in place doesn't grow under the pointer when its state changes.
    func exchange(expanded: Bool?, shownIn: BoardSection) -> BoardExchange {
        switch expanded {
        case true?: excerpt.isEmpty ? .hidden : .full
        case false?: .hidden
        case nil: shownIn == .waiting && (pendingTool != nil || lastAgent != nil) ? .lastMessage : .hidden
        }
    }
}

enum BoardExchange { case hidden, lastMessage, full }

/// View › Bigger/Smaller Text for the board (ThemeManager.textScale); --qa board sets its own.
private struct BoardScaleKey: EnvironmentKey { static let defaultValue: CGFloat = 1 }
extension EnvironmentValues {
    var boardScale: CGFloat {
        get { self[BoardScaleKey.self] }
        set { self[BoardScaleKey.self] = newValue }
    }
}

extension BoardSection {
    /// The state in words, on a card and over its section.
    var words: String {
        switch self {
        case .waiting: "waiting on you"
        case .working: "working"
        case .finished: "finished"
        }
    }
}

// ─── The page: top line, then each section's header and grid ───

struct BoardContent<Card: View>: View {
    let shown: BoardLayout.Arrangement      // what's drawn (held still or live)
    let counts: [BoardSection: Int]         // live, for the top line
    let agyHidden: Int
    let moved: Int                          // cards out of place against live: re-sort shows when > 0
    let resort: () -> Void
    @ViewBuilder let card: (Int) -> Card
    @ObservedObject private var theme = AppModel.shared.theme
    @Environment(\.boardScale) private var scale

    var body: some View {
        let visible = BoardSection.allCases.filter { !(shown[$0] ?? []).isEmpty }
        VStack(alignment: .leading, spacing: 0) {
            topLine
            ForEach(Array(visible.enumerated()), id: \.element) { i, s in
                let ids = shown[s] ?? []
                header(s, number: i + 1, count: ids.count)
                // columns widen with the text, so bigger text gets fewer, wider cards rather than clipped titles
                BoardGrid(minimum: 320 * scale, maximum: 560 * scale) {
                    ForEach(ids, id: \.self) { card($0) }
                }
                .padding(.horizontal, 14)
            }
        }
        .padding(.bottom, 14)
    }

    /// Always drawn at the same height, so re-sort coming and going moves nothing.
    private var topLine: some View {
        HStack(spacing: 0) {
            Text(BoardSection.allCases.map { "\(counts[$0] ?? 0) \($0.words)" }.joined(separator: " · "))
                .foregroundStyle(theme.muted)
            if agyHidden > 0 {
                Text(" · \(agyHidden) agy \(agyHidden == 1 ? "tab" : "tabs") not shown")
                    .foregroundStyle(theme.muted)
                    .help("agy's transcript isn't read yet, so its tabs aren't on the board")
            }
            Spacer(minLength: 8)
            if moved > 0 {
                Button(action: resort) {
                    Text("re-sort").foregroundStyle(theme.accentColor)
                        .padding(.horizontal, 6).frame(maxHeight: .infinity).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(moved == 1 ? "1 session changed state while you were here"
                                 : "\(moved) sessions changed state while you were here")
            }
        }
        .font(ui(11 * scale))
        .lineLimit(1)
        .frame(height: 28 * scale)
        .padding(.horizontal, 14)
        .padding(.top, 6)
    }

    /// The sidebar's tier header in either style: "01 · WAITING ON YOU 3", or "waiting on you 3".
    @ViewBuilder
    private func header(_ s: BoardSection, number: Int, count: Int) -> some View {
        if theme.user.numberedLabels || theme.user.sectionRules {
            ZachLabel(number: theme.user.numberedLabels ? number : nil, title: s.words, count: "\(count)", top: 14, scale: scale)
                .padding(.horizontal, 2)
                .padding(.bottom, 6)
        } else {
            HStack(spacing: 4) {
                Text(s.words)
                Text("\(count)")
            }
            .font(ui(10.5 * scale))
            .foregroundStyle(theme.muted)
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 6)
        }
    }
}

/// GridItem.adaptive(minimum: 320, maximum: 560) with 12 pt spacing, except that every card in a row
/// gets the row's height (a card fills it, its reply row at the bottom). Not lazy: a board is a few
/// dozen cards, and it has to draw offscreen for --qa board too.
struct BoardGrid: Layout {
    var minimum: CGFloat = 320, maximum: CGFloat = 560, spacing: CGFloat = 12

    private func columns(_ width: CGFloat) -> (count: Int, width: CGFloat) {
        let n = max(1, Int((width + spacing) / (minimum + spacing)))
        return (n, min(maximum, max(0, (width - spacing * CGFloat(n - 1)) / CGFloat(n))))
    }

    private func rowHeights(_ subviews: Subviews, _ cols: (count: Int, width: CGFloat)) -> [CGFloat] {
        stride(from: 0, to: subviews.count, by: cols.count).map { start in
            subviews[start..<min(start + cols.count, subviews.count)]
                .map { $0.sizeThatFits(ProposedViewSize(width: cols.width, height: nil)).height }.max() ?? 0
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? minimum
        let rows = rowHeights(subviews, columns(width))
        return CGSize(width: width, height: rows.reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let cols = columns(bounds.width)
        var y = bounds.minY
        for (r, h) in rowHeights(subviews, cols).enumerated() {
            for c in 0..<cols.count {
                let i = r * cols.count + c
                guard i < subviews.count else { break }
                subviews[i].place(at: CGPoint(x: bounds.minX + CGFloat(c) * (cols.width + spacing), y: y),
                                  anchor: .topLeading, proposal: ProposedViewSize(width: cols.width, height: h))
            }
            y += h + spacing
        }
    }
}

// ─── One card ───

struct SessionCardFace: View {
    let item: BoardItem
    let exchange: BoardExchange
    @Binding var draft: String
    var focus: FocusState<Int?>.Binding
    let open: () -> Void
    let send: () -> Void
    let toggle: () -> Void
    let rewrite: () -> Void
    @ObservedObject private var theme = AppModel.shared.theme
    @Environment(\.boardScale) private var scale

    private func f(_ size: CGFloat, bold: Bool = false) -> Font { ui(size * scale, bold: bold) }
    private var toolFont: Font { Font.custom("JetBrains Mono", size: 10 * scale) }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            header
            recapBlock
            nextRow
            exchangeArea
            Spacer(minLength: 0)
            replyRow
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.primary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(item.ask != nil ? theme.attentionColor : Color.primary.opacity(0.12), lineWidth: 1))
    }

    // ─── Header: dot, emoji, title | context, the state in words; opens the tab ───

    private var header: some View {
        Button(action: open) {
            HStack(spacing: 6) {
                PulseDot(color: item.attention ? theme.attentionColor : (item.working ? theme.accentColor : .clear),
                         size: 6, pulsing: item.working && !item.attention)
                FolderSymbol(emoji: item.emoji, path: item.folder, size: 12 * scale, name: item.title)
                (Text(item.title) + Text(item.context.map { " | " + $0 } ?? "").foregroundColor(.secondary))
                    .font(f(12, bold: true)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                stateLine.fixedSize().layoutPriority(1)
                Color.clear.frame(width: canExpand ? 14 * scale : 0, height: 1) // the chevron sits over this
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help([item.title + (item.context.map { " | " + $0 } ?? ""), item.backgroundHelp].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityLabel("Open \(item.title)")
        // set(), not push/pop: cards regroup, and one that moves while hovered would never pop
        .onContinuousHover { phase in
            if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        }
        .overlay(alignment: .trailing) { expander }
    }

    /// "waiting on you · 12m · new · 2 in background": always words beside the dot, never colour alone.
    private var stateLine: Text {
        var t = Text(item.section.words)
            .foregroundColor(item.section == .waiting ? theme.attentionColor : .secondary)
        if let updated = item.updated { t = t + Text(" · " + BoardLayout.age(updated)).foregroundColor(.secondary) }
        if item.unread && item.section == .finished {
            t = t + Text(" · ").foregroundColor(.secondary) + Text("new").foregroundColor(theme.accentColor)
        }
        if let bg = item.background { t = t + Text(" · " + bg).foregroundColor(.secondary) }
        return t.font(f(10.5))
    }

    private var canExpand: Bool { !item.excerpt.isEmpty || item.pendingTool != nil || item.lastAgent != nil }

    /// The chevron's target is the header's full height and 40 pt wide over its end (lessons:
    /// a small control on a row that takes clicks), so a near miss doesn't open the tab instead.
    @ViewBuilder
    private var expander: some View {
        if canExpand {
            let showing = exchange != .hidden
            Button(action: toggle) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9 * scale, weight: .semibold))
                    .rotationEffect(showing ? .zero : .degrees(-90))
                    .foregroundStyle(theme.muted)
                    .frame(width: 40, alignment: .trailing)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(showing ? "Hide last exchange" : "Show last exchange")
            .accessibilityLabel(showing ? "Hide last exchange" : "Show last exchange")
        }
    }

    // ─── Where it's at: the recap, or the agent's last message until there is one ───

    private var fallback: String {
        guard item.hasTranscript else { return "no transcript yet" }
        return item.lastAgent ?? "no reply from the agent yet"
    }

    private var recapBlock: some View {
        let current = item.recapState == .current
        let text = item.recap ?? fallback
        return HStack(alignment: .top, spacing: 4) {
            VStack(alignment: .leading, spacing: 3) {
                Group {
                    if item.recap != nil { Text(text) } else { Text(markdown(text)) }
                }
                .font(f(12))
                .foregroundStyle(current ? AnyShapeStyle(Color.primary) : theme.muted)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .help(text)
                caption
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if item.recap != nil { aiMarks }
        }
    }

    @ViewBuilder
    private var caption: some View {
        switch item.recapState {
        case .writing:
            Text("summarising this session…").font(f(10.5)).foregroundStyle(theme.muted)
        case .none where item.hasTranscript:
            Text("summarising this session…").font(f(10.5)).foregroundStyle(theme.muted)
        case .failed:
            HStack(spacing: 6) {
                Text("couldn't write a recap").foregroundStyle(theme.muted)
                Button(action: rewrite) {
                    Text("try again").foregroundStyle(theme.accentColor)
                        .padding(.vertical, 3).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Ask Claude (haiku) for this session's recap again")
            }
            .font(f(10.5))
        default:
            EmptyView()
        }
    }

    /// The recap is a model's: a sparkle says so (and when), with Retry beside it.
    private var aiMarks: some View {
        let age = item.recapAt.map { " · " + BoardLayout.age($0) } ?? ""
        return HStack(spacing: 0) {
            Image(systemName: "sparkles")
                .font(.system(size: 9 * scale))
                .foregroundStyle(theme.muted)
                .frame(width: 18 * scale, height: 22 * scale)
                .help("Recap written by Claude (haiku)" + age)
                .accessibilityLabel("Recap written by Claude (haiku)" + age)
            Button(action: rewrite) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 9 * scale, weight: .medium))
                    .foregroundStyle(theme.muted)
                    .frame(width: 22 * scale, height: 22 * scale)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(item.recapState == .writing)
            .help("Rewrite recap")
            .accessibilityLabel("Rewrite recap")
        }
        .padding(.top, -3 * scale)
    }

    // ─── The next step: exactly one row ───

    @ViewBuilder
    private var nextRow: some View {
        if let ask = item.ask {
            step("arrow.turn.down.right", "you", color: theme.attentionColor) {
                Text(ask).font(f(12, bold: true)).foregroundStyle(Color.primary).lineLimit(2).help(ask)
            }
        } else if item.section == .working {
            step("terminal", "now", color: nil) {
                Text(item.lastTool ?? "").font(toolFont).foregroundStyle(theme.muted)
                    .lineLimit(1).truncationMode(.tail).help(item.lastTool ?? "")
            }
        } else if item.section == .finished, let next = item.next {
            if !next.isEmpty {
                step("arrow.right", "next", color: nil) {
                    Text(next).font(f(12)).foregroundStyle(item.recapState == .current ? AnyShapeStyle(Color.primary) : theme.muted)
                        .lineLimit(2).help(next)
                }
            } else if item.recapState == .current {
                step("checkmark", "next", color: nil) {
                    Text("nothing left").font(f(12)).foregroundStyle(theme.muted)
                }
            }
        }
    }

    private func step<T: View>(_ symbol: String, _ label: String, color: Color?, @ViewBuilder text: () -> T) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 9 * scale, weight: .semibold))
                .frame(width: 12 * scale)
                .accessibilityHidden(true)
            Text(label).font(f(10.5, bold: true))
                .frame(width: 30 * scale, alignment: .leading)
            text()
        }
        .foregroundStyle(color.map { AnyShapeStyle($0) } ?? theme.muted)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // ─── The last exchange ───

    @ViewBuilder
    private var exchangeArea: some View {
        switch exchange {
        case .hidden: EmptyView()
        case .lastMessage: transcriptBox(maxHeight: 150) { lastMessage }
        case .full: transcriptBox(maxHeight: 220) { excerpt }
        }
    }

    /// Newest at the bottom, as tall as its text up to `maxHeight`, then it scrolls.
    private func transcriptBox<C: View>(maxHeight: CGFloat, @ViewBuilder _ content: () -> C) -> some View {
        ScrollView {
            content()
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(8)
        }
        .defaultScrollAnchor(.bottom)
        .frame(maxHeight: maxHeight * scale)
        .fixedSize(horizontal: false, vertical: true)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
    }

    @ViewBuilder
    private var lastMessage: some View {
        if let t = item.pendingTool {
            VStack(alignment: .leading, spacing: 4) {
                toolLine(t.text)
                if let d = t.detail {
                    Text(d).font(toolFont).foregroundStyle(theme.muted).textSelection(.enabled)
                }
            }
        } else if let m = item.lastAgent {
            Text(markdown(m)).font(f(11.5)).textSelection(.enabled)
        }
    }

    private var excerpt: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(item.excerpt) { m in
                switch m.kind {
                case .user:
                    HStack {
                        Spacer(minLength: 24)
                        Text(markdown(m.text)).font(f(11))
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 8).fill(theme.accentColor.opacity(0.18)))
                    }
                case .assistant:
                    Text(markdown(m.text)).font(f(11))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                case .tool:
                    toolLine(m.text)
                }
            }
        }
    }

    private func toolLine(_ text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "chevron.right").font(.system(size: 8 * scale, weight: .bold))
            Text(text).font(toolFont).lineLimit(1)
        }
        .foregroundStyle(theme.muted)
    }

    // ─── Reply ───

    private var replyRow: some View {
        let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 6) {
            TextField(item.working ? "queue a message…" : "reply…", text: $draft)
                .textFieldStyle(.plain)
                .font(f(11.5))
                .focused(focus, equals: item.id)
                .onSubmit(send)
                .accessibilityLabel("Reply to \(item.title)")
                .padding(.horizontal, 7).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
            Button(action: send) {
                Text("send")
                    .foregroundStyle(empty ? theme.muted : AnyShapeStyle(theme.accentColor))
                    .padding(.horizontal, 4).padding(.vertical, 5)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(f(11))
            .disabled(empty)
            .help("Type this into \(item.title)'s tab")
        }
    }

    private func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}
