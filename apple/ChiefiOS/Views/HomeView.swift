import KnifeKit
import SwiftUI

/// One button.
struct HomeView: View {
    @Environment(ChiefStore.self) private var store
    @Environment(Talk.self) private var talk
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.horizontalSizeClass) private var width
    @FocusState private var typing: Bool

    var body: some View {
        let layout = height == .compact ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 12))
        layout {
            VStack(spacing: 0) {
                notice
                // always the full height, empty or not, so the button is in one place whatever is going on
                ZStack { Color.clear; words }
                    .padding(.top, 1) // keeps long words from sliding under the bar
            }
            if !typing {
                TalkControl(target: .new, size: width == .regular ? 128 : 160) // beside the threads there is less room for Cancel and Type
                    .frame(maxWidth: height == .compact ? 300 : .infinity)
                    .padding(.bottom, height == .compact ? 0 : 24)
            }
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    static func needsYouText(_ n: Int) -> String { n == 1 ? "1 needs you" : "\(n) need you" }

    @ViewBuilder private var notice: some View {
        if !store.phone.signedIn {
            VStack(alignment: .leading, spacing: 4) {
                Label("Sign in to iCloud in Settings, so your Macs can hear you.", systemImage: "icloud.slash")
                Button("Open Settings") { SystemSettings.open() }.buttonStyle(.plainText).padding(.leading, -8)
            }
            .font(.subheadline).foregroundStyle(Color.quietInk)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if !store.needsYou.isEmpty, !talk.isActive, store.draft(.new) == nil {
            Button {
                if store.needsYou.count == 1, let only = store.needsYou.first { store.open(thread: only.id) } else { store.openThreads() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "hand.raised").accessibilityHidden(true)
                    Text(Self.needsYouText(store.needsYou.count))
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).accessibilityHidden(true)
                }
                .foregroundStyle(Color.attention)
            }
            .buttonStyle(.plainText)
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        }
    }

    @ViewBuilder private var words: some View {
        if talk.isActive {
            LiveWords(font: .title2)
        } else if store.draft(.new) != nil {
            DraftEditor(target: .new, typing: $typing)
        } else if let problem = talk.problem {
            ProblemText(problem: problem, target: .new)
        } else if let id = store.justSent, let t = store.thread(id) {
            JustSent(thread: t)
        }
    }
}

/// What he just said, and what is happening to it.
private struct JustSent: View {
    var thread: TalkThread
    @Environment(ChiefStore.self) private var store

    var body: some View {
        let status = store.status(thread)
        let text = store.state.messages(in: thread.id).first?.text ?? thread.title
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(text).font(.title2).foregroundStyle(Color.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { line(status); Spacer(minLength: 8); action(status) }
                    VStack(alignment: .leading, spacing: 4) { line(status); action(status) }
                }
            }
            .padding(.vertical, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.bottom)
    }

    private func line(_ status: TalkStatus) -> some View {
        Label(status.full, systemImage: status.symbol)
            .font(.body).foregroundStyle(status.needsYou ? Color.attention : .quietInk)
            .accessibilityAddTraits(.updatesFrequently)
    }

    @ViewBuilder private func action(_ status: TalkStatus) -> some View {
        if status == .holding {
            Button("Undo") { store.undo(threadId: thread.id) }.buttonStyle(.quiet)
        } else {
            Button("Open Thread") { store.open(thread: thread.id) }.buttonStyle(.plainText)
        }
    }
}

enum SystemSettings {
    @MainActor static func open() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
}
