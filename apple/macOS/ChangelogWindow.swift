import AppKit
import SwiftUI
import KnifeKit

// ─── Knife Terminal › Changelog: who added what ───
// The repo's history as it was when this copy was built (apple/changelog.sh writes it into the app).

@MainActor
final class ChangelogWindow {
    static let shared = ChangelogWindow()
    private var window: NSWindow?

    static func bundled() -> Changelog {
        Changelog(log: Bundle.main.url(forResource: "changelog", withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "")
    }

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 680), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "Changelog"; w.isReleasedWhenClosed = false
            w.contentMinSize = NSSize(width: 420, height: 300)
            w.contentView = NSHostingView(rootView: ChangelogView(log: Self.bundled()))
            w.center(); window = w
        }
        window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
}

struct ChangelogView: View {
    let log: Changelog
    @State var person: String?          // nil: everyone, the newest few of each
    @ObservedObject private var theme = AppModel.shared.theme

    private static let few = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if log.people.isEmpty {
                Text("This copy of Knife was built outside its git repo, so it has no history to show.")
                    .font(ui(12)).foregroundStyle(theme.muted).padding(18)
                Spacer(minLength: 0)
            } else {
                people
                Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(log.people.filter { person == nil || $0.name == person }) { section($0) }
                    }
                    .padding(.horizontal, 18).padding(.bottom, 18)
                }
                .id(person) // each choice starts at its top
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: theme.nsColor(theme.current.background)))
    }

    private var people: some View {
        ZachFlow(hSpacing: 6, vSpacing: 6) {
            chip("Everyone", nil)
            ForEach(log.people) { chip($0.name, $0.name) }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    private func chip(_ label: String, _ name: String?) -> some View {
        let on = person == name
        return Button { person = name } label: {
            Text(label).font(ui(12)).lineLimit(1)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(on ? 0.14 : 0)))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.15), lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private func section(_ p: Changelog.Person) -> some View {
        let shown = person == nil ? Array(p.changes.prefix(Self.few)) : p.changes
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(p.name).font(ui(15, bold: true))
            Text(p.changes.count == 1 ? "1 change" : "\(p.changes.count) changes").font(ui(11)).foregroundStyle(theme.muted)
        }
        .padding(.top, 20).padding(.bottom, 6)
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
        ForEach(Array(shown.enumerated()), id: \.element.id) { i, c in
            // the date once per day, on its first change
            row(c, date: i == 0 || shown[i - 1].date != c.date)
        }
        if shown.count < p.changes.count {
            Button("Show all \(p.changes.count)") { person = p.name }
                .buttonStyle(.plain).font(ui(11)).foregroundStyle(theme.accentColor)
                .padding(.leading, 92).padding(.top, 4)
                .accessibilityLabel("Show all \(p.changes.count) changes by \(p.name)")
        }
    }

    private func row(_ c: Changelog.Change, date: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(c.date).font(ui(11)).monospacedDigit().foregroundStyle(theme.muted)
                .opacity(date ? 1 : 0)
                .frame(width: 80, alignment: .leading)
            (Text(c.version.map { $0 + "  " } ?? "").foregroundColor(.secondary) + Text(c.text))
                .font(ui(12)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .help(c.id)
    }
}
