import SwiftUI

/// The record button, with Cancel on one side while it listens and Type on the other while it doesn't.
struct TalkControl: View {
    var target: Target
    var size: CGFloat
    @Environment(ChiefStore.self) private var store
    @Environment(Talk.self) private var talk
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                RecordButton(size: size)
                HStack {
                    if talk.isActive, talk.phase != .finishing {
                        SideButton(title: "Cancel", symbol: "xmark") { Task { await talk.cancel() } }
                    }
                    Spacer()
                    if !talk.isActive, store.draft(target) == nil {
                        SideButton(title: "Type", symbol: "keyboard") { store.startTyping(target) }
                    }
                }
            }
            // beside a conversation, very large text needs the room more than a hint does
            if size > 100 || talk.isActive || !type.isAccessibilitySize { Caption() }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2) // past 200 %; it stays on screen, so it can't take all of it
    }

    private struct Caption: View {
        @Environment(Talk.self) private var talk
        @Environment(ChiefStore.self) private var store

        var body: some View {
            Group {
                if let start = talk.startedAt {
                    TimelineView(.periodic(from: start, by: 1)) { c in
                        let time = Text(Clock.text(c.date.timeIntervalSince(start))).monospacedDigit().fontWeight(.medium).foregroundStyle(Color.attention)
                        Text("\(time)  \(Text(text).foregroundStyle(Color.quietInk))").accessibilityLabel(text)
                    }
                } else {
                    Text(text).foregroundStyle(Color.quietInk)
                }
            }
            .font(.subheadline)
            .multilineTextAlignment(.center)
            .lineLimit(2, reservesSpace: true) // always two lines tall: the button must not move under a second tap
            .fixedSize(horizontal: false, vertical: true)
        }

        private var text: String {
            switch talk.phase {
            case .idle: return store.draft(store.openTarget) == nil ? "Tap or hold to talk" : "Tap or hold to add more"
            case .starting: return "One moment"
            case .listening:
                if talk.downloadingModel { return "Listening. The words will show in a moment." }
                return talk.quiet ? "Still listening" : "Listening. Tap to finish."
            case .finishing: return talk.downloadingModel ? "Getting speech ready, the first time only" : "Writing it down"
            }
        }
    }
}

private struct SideButton: View {
    var title: String
    var symbol: String
    var action: () -> Void
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.title3).frame(height: 26)
                if !type.isAccessibilitySize { Text(title).font(.footnote) }
            }
            .foregroundStyle(Color.quietInk)
            .frame(minWidth: 60, minHeight: 60)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityShowsLargeContentViewer { Label(title, systemImage: symbol) }
    }
}

struct RecordButton: View {
    var size: CGFloat
    @Environment(ChiefStore.self) private var store
    @Environment(Talk.self) private var talk
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var pressing = false
    @State private var rule = PressRule()

    private var listening: Bool { talk.phase == .listening }

    var body: some View {
        ZStack {
            // the ring says "recording" by being there; how far out it is follows the voice
            Circle().strokeBorder(Color.attention, lineWidth: 3)
                .frame(width: size + 20, height: size + 20)
                .scaleEffect(reduceMotion ? 1 : 1 + CGFloat(talk.level) * 0.12)
                .opacity(listening ? 1 : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: talk.level)
            Circle().fill(listening ? Color.attention : .solid)
                .frame(width: size, height: size)
            glyph
        }
        .frame(width: size + 20, height: size + 20)
        .scaleEffect(pressing && !reduceMotion ? 0.97 : 1)
        .animation(.snappy(duration: 0.15), value: pressing)
        .contentShape(.circle)
        .gesture(DragGesture(minimumDistance: 0)
            .updating($pressing) { _, p, _ in p = true }
            // Both ways in begin at the touch. The times are the finger's, not this code's, so a busy moment doesn't
            // turn a tap into a hold.
            .onChanged { v in if !rule.pressing { act(rule.down(active: talk.isActive, now: v.time)) } }
            .onEnded { v in act(rule.up(active: talk.isActive, now: v.time)) })
        .onChange(of: pressing) { _, down in
            // a gesture the system takes away never ends; it counts as let go
            guard !down else { return }
            Task { try? await Task.sleep(for: .milliseconds(100)); act(rule.up(active: talk.isActive, now: Date())) }
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: listening)
        .focusable()
        .onKeyPress(.space) { toggle(); return .handled }
        .onKeyPress(.return) { toggle(); return .handled }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(listening ? "Finish" : "Talk")
        .accessibilityValue(value)
        .accessibilityHint(listening ? "Sends what you said" : "Starts recording")
        .accessibilityAddTraits([.isButton, .startsMediaSession])
        .accessibilityAction { toggle() }
        .accessibilityIdentifier("record")
    }

    private func act(_ action: PressRule.Action) {
        switch action {
        case .start: store.startTalking()
        case .finish: store.finishTalking()
        case .none: break
        }
    }

    private func toggle() { talk.isActive ? store.finishTalking() : store.startTalking() }

    private var value: String {
        switch talk.phase {
        case .idle: return ""
        case .starting: return "Starting"
        case .listening: return "Listening"
        case .finishing: return "Writing it down"
        }
    }

    @ViewBuilder private var glyph: some View {
        switch talk.phase {
        case .idle:
            Image(systemName: "mic").font(.system(size: size * 0.32, weight: .regular)).foregroundStyle(Color.onSolid)
        case .listening:
            RoundedRectangle(cornerRadius: size * 0.05).fill(Color.onAttention).frame(width: size * 0.26, height: size * 0.26)
        case .starting, .finishing:
            ProgressView().controlSize(.large).tint(Color.onSolid)
        }
    }
}

/// The words as they are heard: settled ones in ink, the ones still being worked out quieter.
struct LiveWords: View {
    var font: Font
    @Environment(Talk.self) private var talk
    @Environment(ChiefStore.self) private var store

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if talk.target != store.openTarget { Text(elsewhere).font(.subheadline).foregroundStyle(Color.quietInk) }
                if let d = store.draft(talk.target), !d.text.isEmpty { Text(d.text).foregroundStyle(Color.quietInk) }
                if !talk.words.isEmpty {
                    Text("\(Text(talk.settled.drop(while: \.isWhitespace)).foregroundStyle(Color.ink))\(Text(talk.tail).foregroundStyle(Color.quietInk))")
                        .accessibilityLabel(talk.words)
                }
            }
            .font(font)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 16)
        }
        .defaultScrollAnchor(.bottom)
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityIdentifier("words")
    }

    private var elsewhere: String {
        guard let id = talk.target.threadId, let t = store.thread(id) else { return "For a new thread" }
        return "For “\(t.title)”"
    }
}

/// Words he can fix before they go: typed, taken back, or kept from a recording that ended by itself.
struct DraftEditor: View {
    var target: Target
    var typing: FocusState<Bool>.Binding
    @Environment(ChiefStore.self) private var store

    var body: some View {
        let draft = store.draft(target) ?? Draft()
        let noWords = draft.reason == .noWords && draft.text.isEmpty
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let why = Self.why(draft) {
                    Text(why).font(.subheadline).foregroundStyle(Color.quietInk).fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(target == .new ? "Request" : "Message").font(.footnote.weight(.medium)).foregroundStyle(Color.quietInk).accessibilityHidden(true)
                    TextField(target == .new ? "Request" : "Message", text: Binding(get: { store.draft(target)?.text ?? "" }, set: { store.edit(target, text: $0) }),
                              prompt: Text("What should Chief do?").foregroundStyle(Color.quietInk), axis: .vertical)
                        .font(.body).foregroundStyle(Color.ink)
                        .lineLimit(1...8)
                        .focused(typing)
                        .accessibilityLabel(target == .new ? "Request" : "Message")
                        .accessibilityIdentifier("draft")
                        .padding(.vertical, 12).padding(.horizontal, 14)
                        .background(Color.fill, in: .rect(cornerRadius: 14))
                }
                ButtonRow {
                    if noWords {
                        Button(store.retrying == target ? "Trying Again…" : "Try Again") { Task { await store.retryWords(target) } }
                            .buttonStyle(.solid).disabled(store.retrying != nil)
                    } else {
                        Button("Send") { typing.wrappedValue = false; store.sendDraft(target) }
                            .buttonStyle(.solid)
                            .disabled(draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .keyboardShortcut(.return, modifiers: .command)
                    }
                    Button(noWords ? "Delete Recording" : draft.reason == .typed ? "Cancel" : "Delete") { typing.wrappedValue = false; store.deleteDraft(target) }
                        .buttonStyle(.quiet)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.vertical, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.bottom, for: .alignment)
        .scrollDismissesKeyboard(.interactively)
        .onAppear { if draft.text.isEmpty && draft.reason == .typed || draft.reason == .undone { typing.wrappedValue = true } }
    }

    static func why(_ d: Draft) -> String? {
        switch d.reason {
        case .typed: return nil
        case .undone: return "Not sent. Fix the words and send them again."
        case .interrupted: return "The recording was interrupted. This is what you said so far."
        case .background: return "The recording stopped when you left. This is what you said so far."
        case .silence: return "It went quiet, so the recording stopped. This is what you said."
        case .noWords: return "Your recording is saved, but it couldn’t be turned into words. Try again, or type it."
        case .recovered: return d.text.isEmpty ? "Chief closed while you were talking. Your recording is saved. Turn it into words, or type it." : "Chief closed while you were talking. This is what you said before."
        }
    }
}

struct ProblemText: View {
    var problem: Talk.Problem
    var target: Target
    @Environment(ChiefStore.self) private var store

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Label(problem.text, systemImage: problem == .microphoneDenied ? "mic.slash" : "exclamationmark.circle")
                    .font(.body).foregroundStyle(Color.ink)
                if problem != .nothingHeard {
                    ButtonRow {
                        if problem == .microphoneDenied { Button("Open Settings") { SystemSettings.open() }.buttonStyle(.solid) }
                        Button("Type Instead") { store.startTyping(target) }.buttonStyle(.quiet)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.bottom)
    }
}
