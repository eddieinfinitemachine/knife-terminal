import AppKit
import SwiftUI
import KnifeKit

// ─── Linear: what an issue's name on screen stands for ───
// Off until there's a key in Settings › Linear. With one, the workspace's team names are read at launch (and
// hourly, when Knife comes forward): that's how the terminal tells ENG-123 from UTF-8. An issue is asked for
// only when the pointer is on it.

@MainActor
final class LinearIssues: ObservableObject {
    static let shared = LinearIssues()

    enum Answer: Equatable { case issue(LinearIssue), problem(String) }

    @Published private(set) var workspace: LinearWorkspace? // nil: no key, or not read yet, so nothing is linked
    @Published private(set) var status = ""                 // for Settings
    @Published private(set) var hasKey = false
    private var key: String?
    private var readAt = Date.distantPast
    private var reads = 0 // a newer key calls off a read still going
    private var answers: [String: (answer: Answer, at: Date)] = [:]
    private var asking: Set<String> = []
    private static let account = "linear"

    /// The Keychain is read off the main thread: it can stop to ask the user.
    func refresh() {
        reads += 1
        let me = reads
        readAt = Date()
        Task {
            let k = await Task.detached { AgentAuth.key(account: Self.account) }.value
            guard me == reads else { return }
            key = k; hasKey = k != nil
            guard let k else { status = ""; return take(nil) }
            status = "Connecting…"
            do {
                let w = try LinearAPI.workspace(from: try await Self.fetch(LinearAPI.workspaceRequest(key: k)))
                guard me == reads else { return }
                status = "Connected to \(w.name)"
                take(w)
            } catch {
                guard me == reads else { return }
                status = Self.words(error)
                if error as? LinearAPI.Problem == .badKey { take(nil) } // offline: what was read before still holds
                readAt = .distantPast // again when Knife next comes forward
            }
        }
    }

    func refreshIfStale() {
        if hasKey, Date().timeIntervalSince(readAt) > 3600 { refresh() }
    }

    func setKey(_ k: String?) {
        guard AgentAuth.setKey(account: Self.account, k) else { status = "Couldn’t save the key in the Keychain"; return }
        key = nil; answers = [:]; asking = []
        take(nil)
        refresh()
    }

    /// Also how `--qa linear` stands in for the network.
    func take(_ w: LinearWorkspace?, answers known: [String: Answer] = [:]) {
        for (id, a) in known { answers[id] = (a, .distantFuture) }
        guard w != workspace else { return }
        workspace = w
        for wc in AppModel.shared.windows { wc.activeTab?.view.scheduleLinkScan() }
        for m in AppModel.shared.minis { m.term.scheduleLinkScan() }
    }

    func known(_ id: String) -> Answer? { answers[id]?.answer }

    /// Ask for an issue unless the last answer is under a minute old; `known` has it when it's in.
    /// A problem is asked about again every time.
    func look(up id: String) async {
        if let a = answers[id], Date().timeIntervalSince(a.at) < 60 { return }
        guard let key, asking.insert(id).inserted else { return }
        if case .problem? = known(id) { answers[id] = nil }
        var a: Answer, at = Date()
        do { a = .issue(try LinearAPI.issue(from: try await Self.fetch(LinearAPI.issueRequest(id, key: key)))) }
        catch { a = .problem(Self.words(error)); at = .distantPast }
        guard self.key == key else { return }
        asking.remove(id)
        answers[id] = (a, at)
    }

    /// The body whatever the HTTP status: Linear says what's wrong in it.
    nonisolated private static func fetch(_ r: URLRequest) async throws -> Data { try await URLSession.shared.data(for: r).0 }

    private static func words(_ e: Error) -> String {
        switch e as? LinearAPI.Problem {
        case .badKey: return "Linear didn’t accept the key"
        case .notFound: return "Your key can’t see an issue with this name"
        case .busy: return "Linear is limiting requests. Try again in a while"
        case .unreadable: return "Linear sent an answer Knife can’t read"
        case nil: return "Couldn’t reach Linear"
        }
    }
}

// ─── The card ───

/// Never takes the pointer: the click goes to the terminal under it.
final class LinearCardHost: NSHostingView<LinearCard> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct LinearCard: View {
    let id: String
    let answer: LinearIssues.Answer? // nil: still asking
    private let theme = AppModel.shared.theme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch answer {
            case .issue(let i)?:
                HStack(spacing: 6) {
                    Text(i.id)
                    Circle().fill(Self.color(i.stateColor) ?? .secondary).frame(width: 7, height: 7)
                    Text(i.state)
                }
                .font(ui(11)).foregroundStyle(.secondary).lineLimit(1)
                Text(i.title).font(ui(13, bold: true)).lineLimit(3)
                if !i.summary.isEmpty { Text(i.summary).font(ui(11)).foregroundStyle(.secondary).lineLimit(3) }
                let facts = [i.assignee ?? "Unassigned", i.project, i.priority].compactMap { $0 }
                Text(facts.joined(separator: " · ")).font(ui(11)).foregroundStyle(.secondary).lineLimit(1)
            case .problem(let words)?:
                Text(id).font(ui(11)).foregroundStyle(.secondary)
                Text(words).font(ui(12))
            case nil:
                Text(id).font(ui(11)).foregroundStyle(.secondary)
                Text("Loading…").font(ui(12)).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(width: 320, alignment: .leading)
        .background(Color(nsColor: theme.nsColor(theme.current.background)))
        .overlay(Rectangle().stroke(Color.primary.opacity(0.2), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    private static func color(_ hex: String?) -> Color? {
        guard let hex, hex.count == 7, hex.first == "#", let n = Int(hex.dropFirst(), radix: 16) else { return nil }
        return Color(red: Double(n >> 16 & 255) / 255, green: Double(n >> 8 & 255) / 255, blue: Double(n & 255) / 255)
    }
}

// ─── Settings › Linear ───

struct LinearKeyRow: View {
    @ObservedObject private var linear = LinearIssues.shared
    @State private var text = ""

    var body: some View {
        if linear.hasKey {
            LabeledContent(linear.status) { Button("Remove Key") { linear.setKey(nil) } }
        } else {
            HStack {
                SecureField("API key", text: $text, prompt: Text("lin_api_…")).onSubmit(save)
                Button("Connect", action: save).disabled(trimmed.isEmpty)
            }
            if !linear.status.isEmpty { Text(linear.status).foregroundStyle(.secondary) }
        }
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func save() {
        guard !trimmed.isEmpty else { return }
        linear.setKey(trimmed)
        text = ""
    }
}
