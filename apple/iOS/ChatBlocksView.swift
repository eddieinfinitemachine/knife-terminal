import SwiftUI
import UIKit
import KnifeKit

// ─── Timeline Grouping (folds consecutive tool calls into expandable step ledgers) ───

enum ChatTimelineItem: Identifiable, Equatable {
    case message(ChatMessage)
    case toolRun(id: String, steps: [ChatMessage])

    var id: String {
        switch self {
        case .message(let m): return m.id
        case .toolRun(let id, _): return "run-" + id
        }
    }
}

enum ChatTimelineBuilder {
    static func build(messages: [ChatMessage], echoes: [SentEcho]) -> [ChatTimelineItem] {
        var items: [ChatTimelineItem] = []
        var run: [ChatMessage] = []

        func flushRun() {
            guard let first = run.first else { return }
            if run.count == 1 {
                items.append(.message(first))
            } else {
                items.append(.toolRun(id: first.id, steps: run))
            }
            run.removeAll(keepingCapacity: true)
        }

        for msg in messages {
            if msg.kind == .tool {
                run.append(msg)
            } else {
                flushRun()
                items.append(.message(msg))
            }
        }
        flushRun()

        for echo in echoes {
            items.append(.message(ChatMessage(
                id: "echo-\(echo.id.uuidString)",
                kind: .user,
                text: echo.text,
                detail: "Sending…"
            )))
        }
        return items
    }

    /// Maps a tool call summary ("Read Foo.swift", "Bash · make test") to a semantic SF Symbol.
    static func symbol(forToolText text: String) -> String {
        let lower = text.trimmingCharacters(in: .whitespaces).lowercased()
        if lower.hasPrefix("read") { return "doc.text" }
        if lower.hasPrefix("edit") || lower.hasPrefix("write") || lower.hasPrefix("multiedit") { return "pencil" }
        if lower.hasPrefix("bash") || lower.hasPrefix("shell") || lower.hasPrefix("make ") || lower.hasPrefix("git ") { return "terminal" }
        if lower.hasPrefix("grep") || lower.hasPrefix("glob") || lower.hasPrefix("search") || lower.hasPrefix("find") { return "magnifyingglass" }
        if lower.hasPrefix("web") || lower.hasPrefix("fetch") { return "globe" }
        if lower.hasPrefix("agent") || lower.hasPrefix("task") { return "person.2" }
        if lower.hasPrefix("todo") { return "checklist" }
        return "wrench.and.screwdriver"
    }

    /// Compact summary of tool names in a run: "Read, Edit ×2, Bash".
    static func runSummary(_ steps: [ChatMessage]) -> String {
        var counts: [(String, Int)] = []
        for step in steps {
            let token = step.text
                .components(separatedBy: " · ")[0]
                .components(separatedBy: " ")[0]
                .trimmingCharacters(in: .whitespaces)
            let name = token.isEmpty ? "Tool" : token
            if let idx = counts.firstIndex(where: { $0.0 == name }) {
                counts[idx].1 += 1
            } else {
                counts.append((name, 1))
            }
        }
        return counts.map { $0.1 > 1 ? "\($0.0) ×\($0.1)" : $0.0 }.joined(separator: ", ")
    }
}

// ─── Cached Markdown Parsing (avoids regex work on every scroll frame) ───

@MainActor
final class ChatRenderCache {
    static let shared = ChatRenderCache()
    private var blocksCache: [String: [ChatBlock]] = [:]
    private var inlineCache: [String: AttributedString] = [:]

    func blocks(for text: String) -> [ChatBlock] {
        if let hit = blocksCache[text] { return hit }
        if blocksCache.count > 240 { blocksCache.removeAll(keepingCapacity: true) }
        let parsed = ChatMarkdown.blocks(text)
        blocksCache[text] = parsed
        return parsed
    }

    func inline(for text: String, palette: KnifePalette) -> AttributedString {
        let key = (palette.isDark ? "d:" : "l:") + text
        if let hit = inlineCache[key] { return hit }
        if inlineCache.count > 600 { inlineCache.removeAll(keepingCapacity: true) }
        var attr = (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
        for run in attr.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                attr[run.range].font = mono(14, relativeTo: .callout)
                attr[run.range].foregroundColor = palette.codeText
                attr[run.range].backgroundColor = palette.inlineCodeBg
            } else if run.link != nil {
                attr[run.range].foregroundColor = palette.accent
                attr[run.range].underlineStyle = .single
            }
        }
        inlineCache[key] = attr
        return attr
    }
}

// ─── Assistant Rich Markdown Message ───

struct AssistantMessageView: View {
    let text: String
    let palette: KnifePalette

    private var blocks: [ChatBlock] { ChatRenderCache.shared.blocks(for: text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func blockView(_ block: ChatBlock) -> some View {
        switch block {
        case .heading(let level, let content):
            let size: CGFloat = level == 1 ? 20 : level == 2 ? 18 : 16
            let style: Font.TextStyle = level == 1 ? .title3 : .headline
            Text(ChatRenderCache.shared.inline(for: content, palette: palette))
                .font(ui(size, bold: true, relativeTo: style))
                .foregroundStyle(palette.inkStrong)
                .padding(.top, level <= 2 ? 6 : 2)
                .accessibilityAddTraits(.isHeader)

        case .code(let lines):
            CodeBlockCard(code: lines.joined(separator: "\n"), palette: palette)

        case .item(let depth, let marker, let content):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker)
                    .font(ui(15, bold: true, relativeTo: .body))
                    .monospacedDigit()
                    .foregroundStyle(palette.accent)
                    .frame(minWidth: 14, alignment: .leading)
                Text(ChatRenderCache.shared.inline(for: content, palette: palette))
                    .font(ui(16, relativeTo: .body))
                    .tracking(palette.isDark ? 0.15 : 0)
                    .lineSpacing(4)
                    .foregroundStyle(palette.ink)
            }
            .padding(.leading, CGFloat(min(depth, 4)) * 16)

        case .quote(let content):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(palette.accent.opacity(0.7))
                    .frame(width: 3)
                Text(ChatRenderCache.shared.inline(for: content, palette: palette))
                    .font(ui(15, relativeTo: .body))
                    .lineSpacing(3)
                    .foregroundStyle(palette.inkSecondary)
            }
            .padding(.vertical, 2)

        case .rule:
            Rectangle()
                .fill(palette.hairline)
                .frame(height: 1)
                .padding(.vertical, 4)

        case .table(let rows):
            MarkdownTableView(rows: rows, palette: palette)

        case .text(let content):
            Text(ChatRenderCache.shared.inline(for: content, palette: palette))
                .font(ui(16, relativeTo: .body))
                .tracking(palette.isDark ? 0.15 : 0)
                .lineSpacing(4)
                .foregroundStyle(palette.ink)
        }
    }
}

private struct CodeBlockCard: View {
    let code: String
    let palette: KnifePalette
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Code")
                    .font(ui(11, bold: true, relativeTo: .caption2))
                    .foregroundStyle(palette.inkTertiary)
                    .padding(.leading, 12)
                Spacer(minLength: 0)
                Button {
                    UIPasteboard.general.string = code
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.6))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(ui(12, bold: true, relativeTo: .caption))
                        .foregroundStyle(copied ? palette.success : palette.inkSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(KnifePressButtonStyle())
                .accessibilityLabel(copied ? "Code copied" : "Copy code block")
            }
            .padding(.trailing, 4)
            .padding(.vertical, 2)
            .overlay(alignment: .bottom) {
                Rectangle().fill(palette.hairline).frame(height: 0.5)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(mono(13, relativeTo: .footnote))
                    .foregroundStyle(palette.codeText)
                    .lineSpacing(3)
                    .padding(12)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: KnifeMetrics.codeRadius, style: .continuous)
                .fill(palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: KnifeMetrics.codeRadius, style: .continuous)
                .stroke(palette.hairline, lineWidth: 1)
        )
    }
}

private struct MarkdownTableView: View {
    let rows: [[String]]
    let palette: KnifePalette

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                ForEach(rows.indices, id: \.self) { i in
                    GridRow {
                        ForEach(rows[i].indices, id: \.self) { j in
                            Text(ChatRenderCache.shared.inline(for: rows[i][j], palette: palette))
                                .font(ui(14, bold: i == 0, relativeTo: .subheadline))
                                .monospacedDigit()
                                .foregroundStyle(i == 0 ? palette.inkStrong : palette.ink)
                        }
                    }
                    if i == 0 {
                        Rectangle()
                            .fill(palette.hairline)
                            .frame(height: 1)
                            .gridCellUnsizedAxes(.horizontal)
                    }
                }
            }
            .padding(12)
        }
        .background(
            RoundedRectangle(cornerRadius: KnifeMetrics.codeRadius, style: .continuous)
                .fill(palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: KnifeMetrics.codeRadius, style: .continuous)
                .stroke(palette.hairline, lineWidth: 1)
        )
    }
}

// ─── User Message Bubble ───

struct UserMessageBubble: View {
    let message: ChatMessage
    let palette: KnifePalette

    private var isPending: Bool { message.detail != nil }

    var body: some View {
        HStack {
            Spacer(minLength: 44)
            VStack(alignment: .trailing, spacing: 4) {
                Text(message.text)
                    .font(ui(16, relativeTo: .body))
                    .lineSpacing(3)
                    .foregroundStyle(isPending ? palette.inkSecondary : palette.inkStrong)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: KnifeMetrics.bubbleRadius, style: .continuous)
                            .fill(isPending ? palette.surface : palette.accentFill)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: KnifeMetrics.bubbleRadius, style: .continuous)
                            .stroke(isPending ? palette.hairline : palette.accent.opacity(0.22), lineWidth: 1)
                    )
                    .textSelection(.enabled)

                if let detail = message.detail {
                    HStack(spacing: 4) {
                        Image(systemName: detail.lowercased().contains("queue") ? "clock" : "arrow.up.circle")
                            .font(.system(size: 11))
                        Text(detail.capitalized)
                            .font(ui(11, relativeTo: .caption2))
                    }
                    .foregroundStyle(palette.inkTertiary)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("You said: \(message.text)" + (message.detail.map { ", \($0)" } ?? ""))
    }
}

// ─── Tool Step Ledger (Single & Collapsible Multi-Step Runs) ───

struct ToolRunView: View {
    let runID: String
    let steps: [ChatMessage]
    @Binding var expanded: Set<String>
    let palette: KnifePalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private var isOpen: Bool { expanded.contains(runID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                let toggle = {
                    if isOpen { expanded.remove(runID) } else { expanded.insert(runID) }
                }
                if reduceMotion { toggle() } else { withAnimation(.easeOut(duration: 0.18), toggle) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.inkTertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .frame(width: 14)

                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.inkSecondary)

                    Text("\(steps.count) steps · \(ChatTimelineBuilder.runSummary(steps))")
                        .font(ui(13, bold: true, relativeTo: .footnote))
                        .monospacedDigit()
                        .foregroundStyle(palette.inkSecondary)
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                        .multilineTextAlignment(.leading)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, typeSize.isAccessibilitySize ? 8 : 0)
                .frame(minHeight: KnifeMetrics.minTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(steps.count) tool steps: \(ChatTimelineBuilder.runSummary(steps))")
            .accessibilityHint(isOpen ? "Double tap to collapse steps" : "Double tap to inspect steps")

            if isOpen {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(steps) { step in
                        ToolStepRow(step: step, expanded: $expanded, palette: palette, nested: true)
                    }
                }
                .padding(.leading, 18)
                .padding(.trailing, 10)
                .padding(.bottom, 10)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.surface.opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(palette.hairline, lineWidth: 1)
        )
    }
}

struct ToolStepRow: View {
    let step: ChatMessage
    @Binding var expanded: Set<String>
    let palette: KnifePalette
    var nested: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false

    private var isOpen: Bool { expanded.contains(step.id) }
    private var canExpand: Bool { step.detail != nil || step.text.count > 48 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard canExpand else { return }
                let toggle = {
                    if isOpen { expanded.remove(step.id) } else { expanded.insert(step.id) }
                }
                if reduceMotion { toggle() } else { withAnimation(.easeOut(duration: 0.16), toggle) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: ChatTimelineBuilder.symbol(forToolText: step.text))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.inkTertiary)
                        .frame(width: 16)

                    Text(step.text)
                        .font(mono(12, relativeTo: .caption))
                        .foregroundStyle(palette.inkSecondary)
                        .lineLimit(isOpen ? nil : 2)
                        .multilineTextAlignment(.leading)

                    Spacer(minLength: 4)

                    if canExpand {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.inkTertiary)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                    }
                }
                .padding(.horizontal, nested ? 8 : 12)
                .padding(.vertical, 8)
                .frame(minHeight: nested ? 36 : 40, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canExpand)
            .accessibilityLabel("Tool step: \(step.text)")
            .accessibilityHint(canExpand ? (isOpen ? "Double tap to collapse details" : "Double tap to expand details") : "")

            if isOpen, let detail = step.detail, !detail.isEmpty {
                VStack(alignment: .trailing, spacing: 6) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(detail)
                            .font(mono(11, relativeTo: .caption2))
                            .foregroundStyle(palette.inkSecondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button {
                        UIPasteboard.general.string = detail
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.4))
                            copied = false
                        }
                    } label: {
                        Label(copied ? "Copied" : "Copy Output", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(ui(11, bold: true, relativeTo: .caption2))
                            .foregroundStyle(copied ? palette.success : palette.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(KnifePressButtonStyle())
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(palette.canvas.opacity(palette.isDark ? 0.55 : 0.9))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(palette.hairline, lineWidth: 1)
                )
                .padding(.horizontal, nested ? 8 : 12)
                .padding(.bottom, 8)
            }
        }
        .background {
            if !nested {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.surface.opacity(0.65))
            }
        }
        .overlay {
            if !nested {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(palette.hairline, lineWidth: 1)
            }
        }
    }
}

// ─── Live Working Step Ledger + Inline Interrupt ───

struct LiveWorkingBar: View {
    let activeTool: ChatMessage?
    let palette: KnifePalette
    let onStop: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showDetail = false

    private var statusTitle: String {
        guard let tool = activeTool else { return "Working on response…" }
        return tool.text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if typeSize.isAccessibilitySize {
                statusHeader
                stopButton
            } else {
                HStack(spacing: 10) {
                    statusHeader
                    Spacer(minLength: 8)
                    stopButton
                }
            }

            if showDetail, let detail = activeTool?.detail, !detail.isEmpty {
                Text(detail)
                    .font(mono(11, relativeTo: .caption2))
                    .foregroundStyle(palette.inkSecondary)
                    .lineLimit(8)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(palette.canvas.opacity(0.6))
                    )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(palette.workingFill.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(palette.working.opacity(0.28), lineWidth: 1)
        )
    }

    private var statusHeader: some View {
        HStack(alignment: .top, spacing: 10) {
            KnifePulseDot(color: palette.working, size: 8, pulsing: true)
                .padding(.top, 4)

            VStack(alignment: .leading, spacing: 2) {
                Text(activeTool == nil ? "Agent Working" : "Active Step")
                    .font(ui(11, bold: true, relativeTo: .caption2))
                    .foregroundStyle(palette.working)
                Text(statusTitle)
                    .font(activeTool == nil ? ui(13, relativeTo: .footnote) : mono(12, relativeTo: .caption))
                    .foregroundStyle(palette.ink)
                    .lineLimit(showDetail || typeSize.isAccessibilitySize ? nil : 2)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if activeTool?.detail != nil { showDetail.toggle() }
        }
    }

    private var stopButton: some View {
        Button(action: onStop) {
            Label("Stop", systemImage: "stop.fill")
                .font(ui(12, bold: true, relativeTo: .caption))
                .foregroundStyle(palette.danger)
                .padding(.horizontal, 12)
                .frame(minHeight: 36)
                .background(Capsule().fill(palette.dangerFill))
        }
        .buttonStyle(KnifePressButtonStyle())
        .frame(minWidth: KnifeMetrics.minTouchTarget, minHeight: KnifeMetrics.minTouchTarget)
        .accessibilityLabel("Stop agent")
        .accessibilityHint("Sends Escape to interrupt the running turn")
    }
}

// ─── Interactive AskQuestion Card (native Claude Code multi-choice questions) ───

struct AskQuestionCard: View {
    let message: ChatMessage
    let questions: [AskQuestion]
    let isLive: Bool
    let palette: KnifePalette
    @Binding var step: Int
    @Binding var picked: [Int: Set<Int>]
    let sendKeys: ([String]) -> Void

    private var needsReview: Bool { questions.count > 1 || questions.contains(where: \.multiSelect) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                Image(systemName: isLive ? "questionmark.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isLive ? palette.attention : palette.success)
                Text(isLive ? "Input Needed" : (message.answers?.isEmpty == true ? "Dismissed" : "Answered"))
                    .font(ui(12, bold: true, relativeTo: .caption))
                    .foregroundStyle(isLive ? palette.attention : palette.inkSecondary)
                Spacer(minLength: 0)
                if questions.count > 1 && isLive {
                    Text("\(min(step + 1, questions.count)) of \(questions.count)")
                        .font(ui(12, bold: true, relativeTo: .caption))
                        .monospacedDigit()
                        .foregroundStyle(palette.inkTertiary)
                }
            }

            ForEach(questions.indices, id: \.self) { qi in
                let q = questions[qi]
                let selectedSet = picked[qi] ?? []
                let recordedAnswer = message.answers?[q.question]
                let isActiveStep = isLive && qi == step

                VStack(alignment: .leading, spacing: 8) {
                    if let header = q.header, !header.isEmpty {
                        Text(header + (q.multiSelect ? " · Select any" : ""))
                            .font(ui(12, bold: true, relativeTo: .caption))
                            .foregroundStyle(palette.inkSecondary)
                    }

                    Text(q.question)
                        .font(ui(16, bold: true, relativeTo: .headline))
                        .foregroundStyle(palette.inkStrong)

                    VStack(spacing: 8) {
                        ForEach(q.options.indices, id: \.self) { oi in
                            let opt = q.options[oi]
                            let chosen = selectedSet.contains(oi)
                                || recordedAnswer.map { $0.components(separatedBy: ", ").contains(opt.label) } == true

                            Button {
                                UISelectionFeedbackGenerator().selectionChanged()
                                sendKeys(["\(oi + 1)"])
                                if q.multiSelect {
                                    picked[qi, default: []].formSymmetricDifference([oi])
                                } else {
                                    picked[qi] = [oi]
                                    step = qi + 1
                                }
                            } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    if q.multiSelect {
                                        Image(systemName: chosen ? "checkmark.square.fill" : "square")
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundStyle(chosen ? palette.accent : palette.inkTertiary)
                                            .padding(.top, 2)
                                    } else {
                                        Text("\(oi + 1)")
                                            .font(ui(13, bold: true, relativeTo: .footnote))
                                            .monospacedDigit()
                                            .foregroundStyle(chosen ? palette.canvas : palette.accent)
                                            .frame(width: 22, height: 22)
                                            .background(
                                                Circle().fill(chosen ? palette.accent : palette.accentFill)
                                            )
                                    }

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(opt.label)
                                            .font(ui(15, bold: chosen, relativeTo: .body))
                                            .foregroundStyle(palette.inkStrong)
                                            .multilineTextAlignment(.leading)
                                        if let desc = opt.description, !desc.isEmpty {
                                            Text(desc)
                                                .font(ui(13, relativeTo: .footnote))
                                                .foregroundStyle(palette.inkSecondary)
                                                .multilineTextAlignment(.leading)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .frame(minHeight: KnifeMetrics.minTouchTarget, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: KnifeMetrics.cardInnerRadius, style: .continuous)
                                        .fill(chosen ? palette.accentFill : palette.canvas.opacity(palette.isDark ? 0.55 : 0.9))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: KnifeMetrics.cardInnerRadius, style: .continuous)
                                        .stroke(chosen ? palette.accent : palette.hairline, lineWidth: chosen ? 1.5 : 1)
                                )
                            }
                            .buttonStyle(KnifePressButtonStyle())
                            .disabled(!isActiveStep)
                            .accessibilityLabel("Option \(oi + 1): \(opt.label)")
                            .accessibilityValue(chosen ? "Selected" : "")
                        }
                    }

                    if q.multiSelect && isActiveStep {
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            sendKeys(Array(repeating: "\u{1b}[B", count: q.options.count + 1) + ["\r"])
                            step = qi + 1
                        } label: {
                            Text(qi == questions.count - 1 ? "Continue" : "Next Question")
                                .font(ui(15, bold: true, relativeTo: .body))
                                .foregroundStyle(palette.canvas)
                                .frame(maxWidth: .infinity, minHeight: KnifeMetrics.minTouchTarget)
                                .background(
                                    RoundedRectangle(cornerRadius: KnifeMetrics.cardInnerRadius, style: .continuous)
                                        .fill(palette.accent)
                                )
                        }
                        .buttonStyle(KnifePressButtonStyle())
                    }
                }
                .opacity(isLive && qi != step && step < questions.count ? 0.5 : 1)
            }

            if isLive && needsReview && step >= questions.count {
                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    sendKeys(["1"])
                } label: {
                    Text("Submit Answers")
                        .font(ui(15, bold: true, relativeTo: .body))
                        .foregroundStyle(palette.canvas)
                        .frame(maxWidth: .infinity, minHeight: KnifeMetrics.minTouchTarget)
                        .background(
                            RoundedRectangle(cornerRadius: KnifeMetrics.cardInnerRadius, style: .continuous)
                                .fill(palette.accent)
                        )
                }
                .buttonStyle(KnifePressButtonStyle())
            }
        }
        .padding(KnifeMetrics.cardPadding)
        .background(
            RoundedRectangle(cornerRadius: KnifeMetrics.cardOuterRadius, style: .continuous)
                .fill(palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: KnifeMetrics.cardOuterRadius, style: .continuous)
                .stroke(isLive ? palette.attention.opacity(0.75) : palette.hairline, lineWidth: isLive ? 1.5 : 1)
        )
    }
}

// ─── Permission / Screen Prompt Card (Consent Gate with Command Preview) ───

struct PermissionPromptCard: View {
    let prompt: ScreenPrompt
    let answered: Bool
    let palette: KnifePalette
    let onPick: (Int) -> Void
    let onMultiSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: answered ? "checkmark.circle.fill" : "hand.raised.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(answered ? palette.success : palette.attention)
                Text(prompt.title ?? "Confirmation Required")
                    .font(ui(14, bold: true, relativeTo: .subheadline))
                    .foregroundStyle(answered ? palette.success : palette.attention)
                Spacer(minLength: 0)
            }

            if !prompt.body.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(prompt.body, id: \.self) { line in
                        Text(line)
                            .font(mono(13, relativeTo: .footnote))
                            .foregroundStyle(palette.inkStrong)
                            .textSelection(.enabled)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: KnifeMetrics.cardInnerRadius, style: .continuous)
                        .fill(palette.canvas.opacity(palette.isDark ? 0.6 : 0.95))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: KnifeMetrics.cardInnerRadius, style: .continuous)
                        .stroke(palette.hairline, lineWidth: 1)
                )
            }

            if answered {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Response sent — waiting for Mac…")
                        .font(ui(13, relativeTo: .footnote))
                        .foregroundStyle(palette.inkSecondary)
                }
                .padding(.vertical, 4)
            } else {
                VStack(spacing: 8) {
                    ForEach(prompt.options.indices, id: \.self) { i in
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            onPick(i)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text("\(i + 1)")
                                    .font(ui(13, bold: true, relativeTo: .footnote))
                                    .monospacedDigit()
                                    .foregroundStyle(palette.accent)
                                    .frame(width: 22, height: 22)
                                    .background(Circle().fill(palette.accentFill))

                                Text(prompt.options[i])
                                    .font(ui(15, bold: i == 0, relativeTo: .body))
                                    .foregroundStyle(palette.inkStrong)
                                    .multilineTextAlignment(.leading)

                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .frame(minHeight: KnifeMetrics.minTouchTarget, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: KnifeMetrics.cardInnerRadius, style: .continuous)
                                    .fill(i == 0 ? palette.accentFill : palette.canvas.opacity(palette.isDark ? 0.55 : 0.9))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: KnifeMetrics.cardInnerRadius, style: .continuous)
                                    .stroke(i == 0 ? palette.accent.opacity(0.6) : palette.hairline, lineWidth: 1)
                            )
                        }
                        .buttonStyle(KnifePressButtonStyle())
                        .accessibilityLabel("Option \(i + 1): \(prompt.options[i])")
                    }

                    if prompt.multiSelect {
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            onMultiSubmit()
                        } label: {
                            Text("Submit Selections")
                                .font(ui(15, bold: true, relativeTo: .body))
                                .foregroundStyle(palette.canvas)
                                .frame(maxWidth: .infinity, minHeight: KnifeMetrics.minTouchTarget)
                                .background(
                                    RoundedRectangle(cornerRadius: KnifeMetrics.cardInnerRadius, style: .continuous)
                                        .fill(palette.accent)
                                )
                        }
                        .buttonStyle(KnifePressButtonStyle())
                    }
                }
            }
        }
        .padding(KnifeMetrics.cardPadding)
        .background(
            RoundedRectangle(cornerRadius: KnifeMetrics.cardOuterRadius, style: .continuous)
                .fill(palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: KnifeMetrics.cardOuterRadius, style: .continuous)
                .stroke(answered ? palette.success.opacity(0.6) : palette.attention.opacity(0.8), lineWidth: 1.5)
        )
    }
}
