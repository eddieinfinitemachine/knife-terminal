import KnifeKit
import SwiftUI

struct ThreadsPane: View {
    var inDrawer: Bool
    @Environment(ChiefStore.self) private var store
    @State private var search = ""
    @State private var showsArchived = false

    /// Search is for when there is something to search.
    private static let many = 15

    var body: some View {
        let all = store.rows()
        let rows = all.filter(matches)
        let archived = store.rows(archived: true).filter(matches)
        NavigationStack {
            List {
                section("Needs You", rows, .needsYou)
                section("Working", rows, .working)
                section("Earlier", rows, .earlier)
                if !archived.isEmpty {
                    Section {
                        if showsArchived || !search.isEmpty { ForEach(archived) { row($0, archived: true) } }
                        if search.isEmpty {
                            Button(showsArchived ? "Hide Archived" : "Show Archived") { showsArchived.toggle() }
                                .buttonStyle(.plainText).foregroundStyle(Color.quietInk)
                                .listRowBackground(Color.clear).listRowSeparator(.hidden)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .listSectionSpacing(.compact)
            .scrollContentBackground(.hidden)
            .background(Color.page.ignoresSafeArea())
            .overlay { if rows.isEmpty, archived.isEmpty || search.isEmpty { empty(searching: !search.isEmpty) } }
            .modifier(SearchWhenMany(on: all.count >= Self.many, text: $search))
            .navigationTitle("Threads")
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                if inDrawer {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { store.closeThreads() } label: { Label("Close", systemImage: "xmark") }.keyboardShortcut(.cancelAction)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { store.showsSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                }
            }
            .safeAreaInset(edge: .bottom) { undo }
        }
    }

    private func matches(_ r: ChiefStore.Row) -> Bool {
        search.isEmpty || [r.thread.title, r.thread.projectName ?? "", r.lastLine].contains { $0.localizedCaseInsensitiveContains(search) }
    }

    @ViewBuilder private func section(_ title: String, _ rows: [ChiefStore.Row], _ s: TalkStatus.Section) -> some View {
        let mine = rows.filter { $0.status.section == s }
        if !mine.isEmpty {
            Section {
                ForEach(mine) { row($0, archived: false) }
            } header: {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.quietInk).textCase(nil)
            }
        }
    }

    private func row(_ r: ChiefStore.Row, archived: Bool) -> some View {
        Button { store.open(thread: r.id) } label: { ThreadRow(row: r) }
            .buttonStyle(.plain)
            .listRowBackground(store.openThread == r.id && !inDrawer ? Color.fill : Color.clear)
            .listRowSeparatorTint(Color.line)
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button { withAnimation(.snappy(duration: 0.25)) { store.archive(r.thread, !archived) } } label: {
                    Label(archived ? "Unarchive" : "Archive", systemImage: archived ? "tray.and.arrow.up" : "archivebox")
                }
                .tint(Color(white: 0.45))
            }
            .contextMenu {
                Button { store.archive(r.thread, !archived) } label: {
                    Label(archived ? "Unarchive" : "Archive", systemImage: archived ? "tray.and.arrow.up" : "archivebox")
                }
            }
    }

    @ViewBuilder private var undo: some View {
        if let id = store.justArchived, let t = store.thread(id) {
            HStack {
                Text("Archived “\(t.title)”").font(.subheadline).foregroundStyle(Color.ink).lineLimit(2)
                Spacer(minLength: 8)
                Button("Undo") { withAnimation(.snappy(duration: 0.25)) { store.archive(t, false) } }.buttonStyle(.plainText)
            }
            .padding(.horizontal, 16).padding(.vertical, 4)
            .background(Color.fill, in: .rect(cornerRadius: 16))
            .padding(.horizontal, 12).padding(.bottom, 8)
        }
    }

    private func empty(searching: Bool) -> some View {
        VStack(spacing: 6) {
            Text(searching ? "Nothing matches “\(search)”" : "No threads yet").font(.headline).foregroundStyle(Color.ink)
            if !searching { Text("Say what you want done. It shows up here.").font(.subheadline).foregroundStyle(Color.quietInk) }
        }
        .multilineTextAlignment(.center)
        .padding(24)
    }
}

private struct SearchWhenMany: ViewModifier {
    var on: Bool
    @Binding var text: String
    func body(content: Content) -> some View {
        if on { content.searchable(text: $text, prompt: "Search threads") } else { content }
    }
}

struct ThreadRow: View {
    var row: ChiefStore.Row

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(row.thread.title).font(.body.weight(.medium)).foregroundStyle(Color.ink)
            state.font(.subheadline)
            if !row.lastLine.isEmpty, row.lastLine != row.thread.title {
                Text(row.lastLine).font(.subheadline).foregroundStyle(Color.quietInk).lineLimit(2)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private var state: some View {
        let tint = row.status.needsYou ? Color.attention : .quietInk
        let project = row.thread.projectName.map { " · \($0)" } ?? ""
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: row.status.symbol).imageScale(.small).accessibilityHidden(true)
            Text("\(Text(row.status.short).fontWeight(row.status.needsYou ? .medium : .regular))\(Text(project).foregroundStyle(Color.quietInk))")
        }
        .foregroundStyle(tint)
    }
}
