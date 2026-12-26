import Foundation

// ─── The changelog: the repo's own history, by who made each change ───
// Written into the app at build time by apple/changelog.sh; drawn by macOS/ChangelogWindow.swift.

public struct Changelog: Equatable, Sendable {
    public struct Change: Equatable, Identifiable, Sendable {
        public let id: String           // the commit's short hash
        public let date: String         // yyyy-mm-dd
        public let version: String?     // "1.4.43", when the subject starts with one
        public let text: String
    }

    public struct Person: Equatable, Identifiable, Sendable {
        public let name: String
        public let changes: [Change]    // newest first
        public var id: String { name }
    }

    /// Whoever changed something last comes first.
    public let people: [Person]

    /// `log`: a commit a line, newest first: hash, date, author, subject, tab-separated.
    public init(log: String) {
        var order: [String] = [], changes: [String: [Change]] = [:], latest: [String: String] = [:]
        for line in log.split(separator: "\n") {
            let f = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 4, !f[2].isEmpty, Self.isChange(f[3]) else { continue }
            if changes[f[2]] == nil { order.append(f[2]) }
            let (version, text) = Self.split(f[3])
            changes[f[2], default: []].append(Change(id: f[0], date: f[1], version: version, text: text))
            latest[f[2]] = max(latest[f[2]] ?? "", f[1])
        }
        // git lists by commit date, which a merge can put out of step with the author's; ties keep git's order
        let ranked = order.enumerated().sorted { a, b in
            let (x, y) = (latest[a.element] ?? "", latest[b.element] ?? "")
            return x == y ? a.offset < b.offset : x > y
        }
        people = ranked.map { Person(name: $0.element, changes: changes[$0.element] ?? []) }
    }

    /// Notes to ourselves and release bookkeeping change nothing in the app.
    static func isChange(_ subject: String) -> Bool {
        subject.range(of: "^((todo|lessons?|docs|appcast)\\s*:|build [0-9.]+ for the )", options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// "v1.4.43: buttons in the side bar" → ("1.4.43", "buttons in the side bar")
    static func split(_ subject: String) -> (version: String?, text: String) {
        guard let r = subject.range(of: "^v[0-9]+(\\.[0-9]+)+(-[a-z]+)?:\\s+", options: .regularExpression), r.upperBound < subject.endIndex
        else { return (nil, subject) }
        return (String(subject[r].dropFirst().prefix { $0 != ":" }), String(subject[r.upperBound...]))
    }
}
