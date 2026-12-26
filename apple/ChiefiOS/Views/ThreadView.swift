import KnifeKit
import QuickLook
import SwiftUI

/// What he asked, what Chief said, one line for what is going on, and the button to say more.
struct ThreadView: View {
    var thread: TalkThread
    @Environment(ChiefStore.self) private var store
    @Environment(Talk.self) private var talk
    @Environment(\.verticalSizeClass) private var height
    @FocusState private var typing: Bool
    @State private var position = ScrollPosition(idType: String.self)
    @State private var changingWhere = false

    private var target: Target { .thread(thread.id) }
    /// What he is being asked is read from its first line, not from its buttons.
    private var ask: String? { Transcript.openAsk(store.state.messages(in: thread.id), thread: thread)?.id }

    var body: some View {
        let status = store.status(thread)
        let items = Transcript.items(store.state.messages(in: thread.id), thread: thread, status: status)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ForEach(items) { ItemView(item: $0) }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 20)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges) // follows while he is at the end, stays put once he scrolls up
        .scrollPosition($position, anchor: ask == nil ? .bottom : .top)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .safeAreaInset(edge: .bottom, spacing: 0) { foot(status) }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button { changingWhere = true } label: {
                    HStack(spacing: 4) {
                        Text(Words.heading(thread) ?? "Project and Agent").font(.headline).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption.weight(.semibold)).accessibilityHidden(true)
                    }
                    .foregroundStyle(Color.ink)
                    .frame(minHeight: 44).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Changes the project or the agent")
            }
        }
        .sheet(isPresented: $changingWhere) { WhereSheet(thread: thread, working: status.canStop) }
        .task(id: ask) {
            guard let ask else { return }
            await Task.yield() // after the view has its size, or the opening position at the end wins
            position.scrollTo(id: ask, anchor: .top)
        }
        .onAppear {
            if ask == nil, let id = store.scrollAnchor[thread.id] { position.scrollTo(id: id, anchor: .bottom) }
        }
        .onDisappear { store.scrollAnchor[thread.id] = position.viewID(type: String.self) }
    }

    @ViewBuilder private func foot(_ status: TalkStatus) -> some View {
        VStack(spacing: 10) {
            if talk.isActive {
                LiveWords(font: .title3).frame(maxHeight: height == .compact ? 90 : 170).fixedSize(horizontal: false, vertical: talk.words.count < 90)
            } else if store.draft(target) != nil {
                DraftEditor(target: target, typing: $typing).fixedSize(horizontal: false, vertical: true)
            } else if let problem = talk.problem {
                ProblemText(problem: problem, target: target).fixedSize(horizontal: false, vertical: true)
            } else {
                StatusRow(thread: thread, status: status)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !typing { TalkControl(target: target, size: 88) }
        }
        .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 8)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity)
        .background(Color.page.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(Color.line).frame(height: 0.5) }
    }
}

/// The honest state of a thread and the one thing to do about it.
struct StatusRow: View {
    var thread: TalkThread
    var status: TalkStatus
    @Environment(ChiefStore.self) private var store
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        switch status {
        case .done, .question, .approval: EmptyView() // the result, or the question itself, says it
        default:
            if type.isAccessibilitySize { VStack(alignment: .leading, spacing: 4) { line; action }.frame(maxWidth: .infinity, alignment: .leading) }
            else { HStack(alignment: .center, spacing: 12) { line; Spacer(minLength: 0); action } }
        }
    }

    private var line: some View {
        // under a failed result, only what to do about it
        Label(status == .failed ? "Say what to change, or try it again." : status.full, systemImage: status == .failed ? "arrow.uturn.backward" : status.symbol)
            .font(.subheadline).foregroundStyle(Color.quietInk)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var action: some View {
        switch status {
        case .holding: Button("Undo") { store.undo(threadId: thread.id) }.buttonStyle(.quiet)
        case .failed: Button("Try Again") { store.tryAgain(thread) }.buttonStyle(.quiet)
        case .signedOut: Button("Open Settings") { SystemSettings.open() }.buttonStyle(.plainText)
        default: if status.canStop { Button("Stop") { store.stop(thread) }.buttonStyle(.quiet) }
        }
    }
}

struct ItemView: View {
    var item: Transcript.Item

    var body: some View {
        switch item {
        case .you(let m):
            Text(m.text).font(.body).foregroundStyle(Color.ink).textSelection(.enabled)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Color.fill, in: .rect(cornerRadius: 18))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 32)
                .accessibilityLabel("You said: \(m.text)")
        case .note(_, let text):
            Text(text).font(.subheadline).foregroundStyle(Color.quietInk)
        case .live(let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                WorkingDot()
                Text(text).font(.body).foregroundStyle(Color.quietInk)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
        case .result(let m): ResultView(message: m)
        case .ask(let m, let answer, let open):
            if m.kind == .approval { ApprovalCard(message: m, answer: answer, open: open) } else { QuestionView(message: m, answer: answer, open: open) }
        }
    }
}

private struct WorkingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Image(systemName: "circle.dotted").font(.footnote).foregroundStyle(Color.quietInk)
            .symbolEffect(.rotate, options: .repeat(.continuous).speed(0.4), isActive: !reduceMotion)
            .accessibilityHidden(true)
    }
}

struct ResultView: View {
    var message: TalkMessage
    @State private var preview: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if message.payload.ok == false {
                Label("Didn’t work", systemImage: "exclamationmark.triangle").font(.subheadline.weight(.medium)).foregroundStyle(Color.quietInk)
            }
            Text(message.text).font(.body).foregroundStyle(Color.ink).textSelection(.enabled)
            if let file = message.imageFile, let image = UIImage(contentsOfFile: file.path) {
                Button { preview = file } label: {
                    Image(uiImage: image).resizable().scaledToFit()
                        .frame(maxHeight: 420).clipShape(.rect(cornerRadius: 12))
                        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.line) }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Picture of the result").accessibilityHint("Opens it full screen")
            }
            ForEach(message.payload.links ?? [], id: \.self) { link in
                if let url = URL(string: link.url), ["http", "https"].contains(url.scheme?.lowercased()) {
                    Link(destination: url) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(link.title.isEmpty ? url.absoluteString : link.title).font(.body.weight(.medium)).foregroundStyle(Color.ink)
                                Text(url.host() ?? "").font(.footnote).foregroundStyle(Color.quietInk)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "arrow.up.right").foregroundStyle(Color.quietInk).accessibilityHidden(true)
                        }
                        .multilineTextAlignment(.leading)
                        .padding(.vertical, 10).frame(minHeight: 44).contentShape(.rect)
                    }
                    .overlay(alignment: .top) { Rectangle().fill(Color.line).frame(height: 0.5) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .quickLookPreview($preview)
    }
}

struct QuestionView: View {
    var message: TalkMessage
    var answer: TalkMessage?
    var open: Bool
    @Environment(ChiefStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(message.text).font(.body).foregroundStyle(Color.ink).textSelection(.enabled)
            if open {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(message.payload.choices ?? [], id: \.self) { choice in
                        Button { store.choose(choice, for: message) } label: { Text(choice).frame(maxWidth: .infinity) }.buttonStyle(.quiet)
                    }
                    Text((message.payload.choices ?? []).isEmpty ? "Say or type your answer." : "Or say something else.")
                        .font(.subheadline).foregroundStyle(Color.quietInk)
                }
            } else if let choice = answer?.payload.choice {
                Label("You chose “\(choice)”", systemImage: "checkmark").font(.subheadline).foregroundStyle(Color.quietInk)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What will happen, word for word, and two buttons. Nothing is cut: a long letter makes a long card, and the button to
/// approve it comes after the end of the text.
struct ApprovalCard: View {
    var message: TalkMessage
    var answer: TalkMessage?
    var open: Bool
    @Environment(ChiefStore.self) private var store
    @State private var showsText = false

    var body: some View {
        let words = Approval.labels(message)
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                if open { Label("Needs your approval", systemImage: "hand.raised").font(.subheadline.weight(.medium)).foregroundStyle(Color.attention) }
                Text(message.payload.approvalTitle ?? message.text).font(.headline).foregroundStyle(Color.ink)
            }
            if open {
                Rectangle().fill(Color.line).frame(height: 1)
                if let exact = Approval.exact(message) { exactText(exact) } else {
                    Text("The exact text didn’t arrive, so this can’t be approved. Ask Chief to send it again.").font(.body).foregroundStyle(Color.ink)
                }
                Rectangle().fill(Color.line).frame(height: 1)
                if let problem { Label(problem, systemImage: "exclamationmark.circle").font(.subheadline).foregroundStyle(Color.ink) }
                ButtonRow {
                    Button { Task { await store.approve(message) } } label: { Label(words.approve, systemImage: "faceid") }
                        .buttonStyle(.solid)
                        .disabled(!store.gate.isSetUp || Approval.exact(message) == nil)
                    Button(words.decline) { store.decline(message) }.buttonStyle(.quiet)
                }
                Text("To change it, say what’s different. A new one comes back for you to approve.").font(.subheadline).foregroundStyle(Color.quietInk)
            } else {
                Label(outcome(words), systemImage: answer?.payload.approved == true ? "checkmark" : "minus").font(.subheadline).foregroundStyle(Color.quietInk)
                if let exact = Approval.exact(message) {
                    Button(showsText ? "Hide Text" : "Show Text") { showsText.toggle() }.buttonStyle(.plainText).padding(.leading, -8)
                    if showsText { exactText(exact) }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.fill, in: .rect(cornerRadius: 20))
    }

    private func exactText(_ exact: String) -> some View {
        Text(exact).font(Approval.isCode(message) ? .callout.monospaced() : .body).foregroundStyle(Color.ink)
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var problem: String? {
        store.approvalProblem[message.id] ?? (store.gate.isSetUp ? nil : "Set up Face ID or a passcode in Settings to approve this.")
    }

    private func outcome(_ words: (approve: String, decline: String, done: String)) -> String {
        switch answer?.payload.approved {
        case true?: return words.done
        case false?: return "You said no"
        case nil: return answer == nil ? "No longer needed" : "You asked for a change"
        }
    }
}
