import Foundation
import KnifeKit

// Pure Mac-matched sidebar grouping engine for iOS:
// Active (< 24h, working, or needing input) and Dormant (>= 24h idle) tiers,
// nested repo groups under each, Zach dot priority, row title deduplication,
// and persistent fold state.

/// Status dot vocabulary matching Mac ZachChrome (`TabDot`), scoped to states mirrored to iOS.
/// Declared loudest first so folded headers can surface their highest-priority dot via `min()`.
enum SessionDotKind: Int, Comparable, Sendable {
    case needsInput // bright green, 8 pt
    case working    // blue, pulsing, 7 pt
    case idle       // gray filled, 6 pt
    case dormant    // gray hollow ring, 6 pt

    static func < (lhs: SessionDotKind, rhs: SessionDotKind) -> Bool { lhs.rawValue < rhs.rawValue }

    static func of(tab: MirroredTab, tier: SessionTier) -> SessionDotKind {
        if tab.attention { return .needsInput }
        if tab.working { return .working }
        return tier == .dormant ? .dormant : .idle
    }

    /// Loudest dot shown on a folded header (needsInput > working > idle; dormant rings stay quiet).
    static func header(_ dots: [SessionDotKind]) -> SessionDotKind? {
        guard let loudest = dots.min(), loudest <= .idle else { return nil }
        return loudest
    }

    var accessibilityName: String {
        switch self {
        case .needsInput: "needs input"
        case .working: "working"
        case .idle: "idle"
        case .dormant: "old"
        }
    }
}

/// Top-level sidebar tiers matching Mac `TabTier` (24-hour active window).
enum SessionTier: String, CaseIterable, Sendable {
    case active, dormant

    static let activeWindow: TimeInterval = 24 * 60 * 60

    static func of(_ tab: MirroredTab, now: Date = Date()) -> SessionTier {
        if tab.attention || tab.working { return .active }
        if let last = tab.lastActivity {
            return now.timeIntervalSince(last) < activeWindow ? .active : .dormant
        }
        if let dormant = tab.dormant {
            return dormant ? .dormant : .active
        }
        if now.timeIntervalSince(tab.updatedAt) < activeWindow { return .active }
        return .dormant
    }

    var foldKey: String { "tier:" + rawValue }
    var title: String { rawValue.uppercased() }
}

/// Resolved repository/folder identity for a mirrored session.
struct SessionRepoInfo: Equatable, Sendable {
    let key: String
    let name: String
    let path: String?
    let project: ProjectRef?
}

/// One repo group drawn under either the Active or Dormant tier.
struct SessionRepoGroup: Identifiable {
    let id: String // "<tier>:<repoKey>" — also the persisted fold key
    let tier: SessionTier
    let repo: SessionRepoInfo
    let emoji: String
    let tabs: [MirroredTab]
    let loudestDot: SessionDotKind
    let latestUpdatedAt: Date

    var headerDot: SessionDotKind? {
        SessionDotKind.header(tabs.map { SessionDotKind.of(tab: $0, tier: tier) })
    }
}

/// Active or Dormant tier with its ranked repo groups.
struct SessionTierSection: Identifiable {
    let tier: SessionTier
    let repos: [SessionRepoGroup]

    var id: SessionTier { tier }
    var totalCount: Int { repos.reduce(0) { $0 + $1.tabs.count } }

    var headerDot: SessionDotKind? {
        SessionDotKind.header(repos.compactMap(\.headerDot))
    }
}

enum SessionGrouping {
    static let foldsKey = "knife.iosFoldedGroups"
    static let projectsFoldKey = "tier:projects"

    /// Resolves a tab's repo group from its worktree-normalized `cwd`, matching the deepest
    /// known `ProjectRef`, falling back to folder basename, `"jobs"` for job tabs, or `"shell"`.
    static func repoInfo(for tab: MirroredTab, projects: [ProjectRef]) -> SessionRepoInfo {
        if var cwd = tab.cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            for marker in ["/.claude/worktrees/", "/.worktrees/"] {
                if let range = cwd.range(of: marker) {
                    cwd = String(cwd[..<range.lowerBound])
                }
            }
            while cwd.count > 1 && cwd.hasSuffix("/") { cwd.removeLast() }

            if let owner = projects
                .filter({ cwd == $0.path || cwd.hasPrefix($0.path + "/") })
                .max(by: { $0.path.count < $1.path.count }) {
                return SessionRepoInfo(
                    key: "repo:" + owner.path.lowercased(),
                    name: owner.name,
                    path: owner.path,
                    project: owner
                )
            }

            let comps = (cwd as NSString).pathComponents
            let isHome = comps.count == 3 && comps[0] == "/" && comps[1] == "Users"
            let base = isHome ? "~" : (cwd as NSString).lastPathComponent
            if !base.isEmpty && base != "/" {
                return SessionRepoInfo(
                    key: "dir:" + cwd.lowercased(),
                    name: base,
                    path: cwd,
                    project: nil
                )
            }
        }

        if tab.title.lowercased().hasPrefix("job:") {
            return SessionRepoInfo(key: "jobs", name: "jobs", path: nil, project: nil)
        }
        return SessionRepoInfo(key: "shell", name: "shell", path: nil, project: nil)
    }

    /// Groups tabs into Active and Dormant tiers with nested repo groups.
    /// - Active repo groups rank by urgency (`needsInput` > `working` > `idle`), then most recent activity.
    /// - Dormant repo groups rank by most recent activity.
    /// - Within every repo group, tabs sort most-recent-first (`updatedAt` descending, then `order`).
    static func buildTiers(
        tabs: [MirroredTab],
        projects: [ProjectRef],
        now: Date = Date()
    ) -> [SessionTierSection] {
        struct Bucket {
            let tier: SessionTier
            let repo: SessionRepoInfo
            var tabs: [MirroredTab]
        }

        var buckets: [String: Bucket] = [:]
        var insertionOrder: [String] = []

        for tab in tabs {
            let tier = SessionTier.of(tab, now: now)
            let repo = repoInfo(for: tab, projects: projects)
            let id = "\(tier.rawValue):\(repo.key)"
            if var existing = buckets[id] {
                existing.tabs.append(tab)
                buckets[id] = existing
            } else {
                buckets[id] = Bucket(tier: tier, repo: repo, tabs: [tab])
                insertionOrder.append(id)
            }
        }

        let orderIndex = Dictionary(uniqueKeysWithValues: insertionOrder.enumerated().map { ($1, $0) })

        let groups: [SessionRepoGroup] = insertionOrder.compactMap { id in
            guard let bucket = buckets[id] else { return nil }
            let sortedTabs = bucket.tabs.sorted {
                if $0.activityDate != $1.activityDate { return $0.activityDate > $1.activityDate }
                return $0.order < $1.order
            }
            let loudest = sortedTabs
                .map { SessionDotKind.of(tab: $0, tier: bucket.tier) }
                .min() ?? (bucket.tier == .dormant ? .dormant : .idle)
            let latest = sortedTabs.map(\.activityDate).max() ?? .distantPast
            let rawEmoji = sortedTabs.first?.emoji.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let emoji = !rawEmoji.isEmpty
                ? rawEmoji
                : (bucket.repo.path.map { Emoji.forPath($0) } ?? (bucket.repo.name == "jobs" ? "❄️" : "📁"))
            return SessionRepoGroup(
                id: id,
                tier: bucket.tier,
                repo: bucket.repo,
                emoji: emoji,
                tabs: sortedTabs,
                loudestDot: loudest,
                latestUpdatedAt: latest
            )
        }

        return SessionTier.allCases.compactMap { tier in
            let ranked = groups
                .filter { $0.tier == tier }
                .sorted { a, b in
                    if tier == .active && a.loudestDot != b.loudestDot {
                        return a.loudestDot < b.loudestDot
                    }
                    if a.latestUpdatedAt != b.latestUpdatedAt {
                        return a.latestUpdatedAt > b.latestUpdatedAt
                    }
                    return (orderIndex[a.id] ?? 0) < (orderIndex[b.id] ?? 0)
                }
            return ranked.isEmpty ? nil : SessionTierSection(tier: tier, repos: ranked)
        }
    }

    /// Mirrors Mac `TabGroups.showsTierHeaders`: while nothing is active, omit the Dormant tier
    /// header so a list of only idle tabs reads directly as repo groups.
    static func showsTierHeaders(_ tiers: [SessionTierSection]) -> Bool {
        tiers.contains { $0.tier == .active }
    }

    /// Strips a redundant `"<groupName> | "` prefix from Mac's published `displayTitle`
    /// so rows under a repo header show just the session title.
    static func rowTitle(for tab: MirroredTab, groupName: String) -> String {
        let raw = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return groupName }
        if let pipe = raw.range(of: " | ") {
            let prefix = String(raw[..<pipe.lowerBound]).trimmingCharacters(in: .whitespaces)
            let strippedPrefix = String(prefix.drop { !$0.isLetter && !$0.isNumber && $0 != "~" })
            let remainder = String(raw[pipe.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !remainder.isEmpty &&
                (prefix.caseInsensitiveCompare(groupName) == .orderedSame ||
                 strippedPrefix.caseInsensitiveCompare(groupName) == .orderedSame) {
                return remainder
            }
        }
        return raw
    }

    /// Compact dormant age matching Mac `RecentChats.age` (`now`, `12m`, `4h`, `3d`).
    static func compactAge(_ date: Date, now: Date = Date()) -> String {
        let m = max(0, Int(now.timeIntervalSince(date) / 60))
        if m < 1 { return "now" }
        if m < 60 { return "\(m)m" }
        if m < 1440 { return "\(m / 60)h" }
        return "\(m / 1440)d"
    }

    // ─── Fold state helpers (newline-delimited keys) ───

    static func foldedSet(_ raw: String) -> Set<String> {
        Set(raw.split(separator: "\n").map(String.init))
    }

    static func toggledFold(_ key: String, in raw: String) -> String {
        var set = foldedSet(raw)
        if !set.insert(key).inserted { set.remove(key) }
        return set.sorted().joined(separator: "\n")
    }

    static func foldingAll(_ tiers: [SessionTierSection], in raw: String) -> String {
        var set = foldedSet(raw).subtracting(SessionTier.allCases.map(\.foldKey))
        set.formUnion(tiers.flatMap(\.repos).map(\.id))
        return set.sorted().joined(separator: "\n")
    }

    static let unfoldedAll = ""

    /// Unfolds the selected session's repo group (and tier if shown) when selection changes.
    static func revealing(tabId: String?, in tiers: [SessionTierSection], folded raw: String) -> String {
        guard let tabId,
              let group = tiers.flatMap(\.repos).first(where: { $0.tabs.contains { $0.id == tabId } })
        else { return raw }
        var set = foldedSet(raw)
        var changed = set.remove(group.id) != nil
        if showsTierHeaders(tiers), set.remove(group.tier.foldKey) != nil { changed = true }
        return changed ? set.sorted().joined(separator: "\n") : raw
    }
}
