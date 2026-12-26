import Foundation
import KnifeKit

/// A thread as it is read: what he said, what Chief said, and one line for what is going on.
enum Transcript {
    enum Item: Identifiable, Equatable {
        case you(TalkMessage)
        case note(id: String, text: String)                         // stop, switch, a notice
        case ask(TalkMessage, answer: TalkMessage?, open: Bool)     // a question or an approval
        case result(TalkMessage)
        case live(String)                                           // the latest progress, while it works

        var id: String {
            switch self {
            case .you(let m), .result(let m), .ask(let m, _, _): return m.id
            case .note(let id, _): return id
            case .live: return "live"
            }
        }
    }

    /// The question or approval he still owes an answer: the newest one, unless it was answered, the work moved on, or it ended.
    static func openAsk(_ messages: [TalkMessage], thread: TalkThread?) -> TalkMessage? {
        guard let i = messages.lastIndex(where: { $0.kind == .question || $0.kind == .approval }) else { return nil }
        let ask = messages[i]
        if messages.contains(where: { $0.role == .you && $0.replyTo == ask.id }) { return nil }
        if messages[(i + 1)...].contains(where: { $0.kind == .result || $0.payload.command == "stop" }) { return nil }
        if let t = thread, [.done, .failed, .stopped].contains(t.state), t.updatedAt > ask.createdAt { return nil }
        return ask
    }

    static func items(_ messages: [TalkMessage], thread: TalkThread, status: TalkStatus) -> [Item] {
        let open = openAsk(messages, thread: thread)
        var items: [Item] = []
        for m in messages {
            switch m.kind {
            case .request: items.append(.you(m))
            case .answer:
                // a tapped choice or an approval is shown on the question itself
                if m.payload.choice == nil, m.payload.approved == nil { items.append(.you(m)) }
            case .command: items.append(.note(id: m.id, text: m.text))
            case .notice: items.append(.note(id: m.id, text: m.text))
            case .question, .approval:
                items.append(.ask(m, answer: messages.first { $0.role == .you && $0.replyTo == m.id }, open: m.id == open?.id))
            case .result: items.append(.result(m))
            case .started, .progress: break
            }
        }
        if case .working = status, let line = liveLine(messages) { items.append(.live(line)) }
        return items
    }

    /// The newest progress since the last thing anyone else said.
    static func liveLine(_ messages: [TalkMessage]) -> String? {
        guard let last = messages.last(where: { $0.role == .chief || $0.kind != .command }), last.kind == .progress || last.kind == .started else { return nil }
        return last.text.isEmpty ? nil : last.text
    }

    /// Under a thread's title in the list: the newest words, from here or from the Mac.
    static func lastLine(_ messages: [TalkMessage], thread: TalkThread) -> String {
        if let m = messages.last(where: { !$0.text.isEmpty }), m.createdAt >= thread.updatedAt || thread.lastLine.isEmpty { return m.text }
        return thread.lastLine
    }
}

/// "tennis-ios · Claude"
enum Words {
    static let runtimes = ["claude", "agy", "codex"]

    static func runtime(_ r: String?) -> String? {
        switch r {
        case "claude": return "Claude"
        case "agy": return "Antigravity"
        case "codex": return "Codex"
        default: return r
        }
    }

    static func heading(_ t: TalkThread) -> String? {
        let parts = [t.projectName, runtime(t.runtime)].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The names speech should expect.
    static let names = ["Olto", "Knife", "EC Pad", "Codex", "Claude", "Antigravity", "agy", "Walden", "Silo",
                        "Infinite Machine", "Supabase", "Vercel"]
    static func vocabulary(_ machines: some Sequence<TalkMachine>) -> [String] {
        var seen = Set<String>(), out: [String] = []
        let projects = machines.flatMap(\.projects).flatMap { p -> [String] in
            let spoken = p.name.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
            return spoken == p.name ? [p.name] : [spoken, p.name]
        }
        for w in names + projects where !w.isEmpty && seen.insert(w.lowercased()).inserted { out.append(w) }
        return Array(out.prefix(100))
    }

    /// Projects he can move a thread to: the Mac that has the thread first, else the MacBook. One entry per project.
    static func projects(_ machines: some Collection<TalkMachine>, for t: TalkThread) -> [TalkProject] {
        let ordered = machines.sorted { a, b in rank(a, t) < rank(b, t) }
        var seen = Set<String>()
        return ordered.flatMap(\.projects).filter { seen.insert($0.id).inserted }
    }
    private static func rank(_ m: TalkMachine, _ t: TalkThread) -> Int {
        m.id == t.machine ? 0 : m.role == .primary ? 1 : m.role == .backup ? 2 : 3
    }
}
