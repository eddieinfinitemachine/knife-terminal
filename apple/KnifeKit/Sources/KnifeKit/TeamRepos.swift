import Foundation

// ─── New projects: naming one, and picking one from the team's GitHub ───
// Pure: the Mac app runs `gh` and draws the sheets (macOS/NewProject.swift).

public enum ProjectName {
    /// What was typed → a name that works as both a folder and a GitHub repo ("My CRM!" → "My-CRM").
    /// nil when nothing usable is left.
    public static func folder(_ typed: String) -> String? {
        let plain = typed.folding(options: .diacriticInsensitive, locale: nil)
        let dashed = plain.replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "-", options: .regularExpression)
        let name = dashed.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        let short = String(name.prefix(100)).trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return short.isEmpty ? nil : short
    }
}

/// A repo as GitHub's REST API lists it.
public struct TeamRepo: Codable, Equatable, Identifiable, Sendable {
    public let fullName: String      // "owner/name"
    public var description: String?
    public var pushedAt: String?     // ISO 8601, UTC: sorts as text
    public var archived: Bool?

    public var id: String { fullName.lowercased() }
    public var owner: String { String(fullName.prefix { $0 != "/" }) }
    public var name: String { String(fullName.drop { $0 != "/" }.dropFirst()) }

    enum CodingKeys: String, CodingKey {
        case fullName = "full_name", description, pushedAt = "pushed_at", archived
    }

    public init(fullName: String, description: String? = nil, pushedAt: String? = nil, archived: Bool? = nil) {
        self.fullName = fullName; self.description = description; self.pushedAt = pushedAt; self.archived = archived
    }

    /// One page of `gh api …/repos`; nil when it isn't a list of repos.
    public static func page(_ json: String) -> [TeamRepo]? {
        try? JSONDecoder().decode([TeamRepo].self, from: Data(json.utf8))
    }

    /// Several lists as one: each repo once, archived ones left out, last pushed first.
    public static func merged(_ lists: [[TeamRepo]]) -> [TeamRepo] {
        var seen = Set<String>()
        return lists.joined()
            .filter { $0.archived != true && seen.insert($0.id).inserted }
            .sorted { ($0.pushedAt ?? "") > ($1.pushedAt ?? "") }
    }

    /// Which of your orgs are the team: those you work under (~/.knife/config.json's trustedOwners).
    /// None of them listed there: all of them.
    public static func teamOrgs(_ orgs: [String], trusted: [String]) -> [String] {
        let known = Set(trusted.map { $0.lowercased() })
        let team = orgs.filter { known.contains($0.lowercased()) }
        return team.isEmpty ? orgs : team
    }

    /// Repos matching every word typed. A name that starts with what was typed comes first, then
    /// other name matches, then the rest; each group keeps the list's order.
    public static func matching(_ query: String, in repos: [TeamRepo]) -> [TeamRepo] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let words = q.split(separator: " ")
        guard !words.isEmpty else { return repos }
        func rank(_ r: TeamRepo) -> Int? {
            let name = r.name.lowercased()
            if name.hasPrefix(q) { return 0 }
            if words.allSatisfy({ name.contains($0) }) { return 1 }
            let all = r.id + " " + (r.description ?? "").lowercased()
            return words.allSatisfy { all.contains($0) } ? 2 : nil
        }
        let ranked = repos.compactMap { r in rank(r).map { ($0, r) } }
        return (0...2).flatMap { n in ranked.filter { $0.0 == n }.map(\.1) }
    }

    /// "owner/name" or a github.com link typed in full: a repo that needn't be in the list.
    public static func typed(_ text: String) -> TeamRepo? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let host = t.range(of: "^(https?://|ssh://)?([^@/ ]+@)?(www\\.)?github\\.com[/:]", options: [.regularExpression, .caseInsensitive]) {
            t.removeSubrange(host)
            t = t.split(separator: "/").prefix(2).joined(separator: "/") // …/tree/main, …/pull/3
            if let extra = t.firstIndex(where: { $0 == "?" || $0 == "#" }) { t = String(t[..<extra]) }
        }
        if t.hasSuffix(".git") { t.removeLast(4) }
        guard t.range(of: "^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$", options: .regularExpression) != nil else { return nil }
        let repo = TeamRepo(fullName: t)
        return repo.name.allSatisfy { $0 == "." } ? nil : repo // "a/..": not a name, and not a folder to clone into
    }
}
