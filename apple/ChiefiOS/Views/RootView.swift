import SwiftUI

/// Folded: Home or a thread, with the threads in a drawer from the left. Unfolded: the threads beside it.
/// The right-hand side is the same view in both, so a recording, half-typed words, the caret and the scroll position
/// all stay as they are when the phone is folded or unfolded.
struct RootView: View {
    @Environment(ChiefStore.self) private var store
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var store = store
        let wide = width == .regular
        GeometryReader { geo in
            HStack(spacing: 0) {
                if wide {
                    ThreadsPane(inDrawer: false).frame(width: Self.sidebar(geo))
                    Rectangle().fill(Color.line).frame(width: 1).ignoresSafeArea()
                }
                NavigationStack {
                    Group {
                        if let id = store.openThread, let t = store.thread(id) { ThreadView(thread: t).id(id) } else { HomeView() }
                    }
                    .background(Color.page.ignoresSafeArea())
                    .toolbar { DetailBar(wide: wide) }
                    .toolbarTitleDisplayMode(.inline)
                }
                .accessibilityHidden(!wide && store.showsThreads)
            }
            .overlay { if !wide { drawer(geo) } }
        }
        .background(Color.page.ignoresSafeArea())
        .tint(.ink)
        .sheet(isPresented: $store.showsSettings) { SettingsView() }
    }

    /// The threads end at the fold when there is one down the middle; otherwise a readable list width that leaves the
    /// conversation at least 360 points.
    private static func sidebar(_ geo: GeometryProxy) -> CGFloat {
        let whole = geo.size.width
        if #available(iOS 27.1, *) {
            let fold = geo.reservedRegions(kind: .division, options: .includeInactive).first { $0.frame.height > $0.frame.width }
            if let fold, fold.frame.minX > 280, whole - fold.frame.maxX > 360 { return fold.frame.midX }
        }
        return min(360, max(260, min(whole * 0.38, whole - 361)))
    }

    @ViewBuilder private func drawer(_ geo: GeometryProxy) -> some View {
        ZStack(alignment: .leading) {
            if store.showsThreads {
                Color.black.opacity(0.32).ignoresSafeArea()
                    .onTapGesture { store.closeThreads() }
                    .accessibilityHidden(true)
                    .transition(.opacity)
                ThreadsPane(inDrawer: true)
                    .frame(width: min(geo.size.width - 48, 380))
                    .background(Color.page.ignoresSafeArea())
                    .transition(reduceMotion ? .opacity : .move(edge: .leading))
                    .accessibilityAddTraits(.isModal)
                    .accessibilityAction(.escape) { store.closeThreads() }
            } else {
                // a swipe in from the edge; there is no Back here for it to be mistaken for
                Color.clear.frame(width: 16).contentShape(.rect)
                    .gesture(DragGesture(minimumDistance: 12).onEnded { if $0.translation.width > 40 { store.openThreads() } })
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .snappy(duration: 0.25), value: store.showsThreads)
    }
}

private struct DetailBar: ToolbarContent {
    var wide: Bool
    @Environment(ChiefStore.self) private var store

    var body: some ToolbarContent {
        if !wide {
            ToolbarItem(placement: .topBarLeading) {
                Button { store.openThreads() } label: { Label("Threads", systemImage: "line.3.horizontal") }
                    .keyboardShortcut("t", modifiers: .command)
                    .accessibilityValue(store.needsYou.isEmpty ? "" : HomeView.needsYouText(store.needsYou.count))
            }
        }
        if store.openThread != nil {
            ToolbarItem(placement: .topBarTrailing) {
                Button { store.goHome() } label: { Label("New", systemImage: "square.and.pencil") }
                    .keyboardShortcut("n", modifiers: .command)
            }
        }
    }
}
