import Foundation

// The sidebar's tab list: your folders (TabFolders), then active and dormant with repo groups under each. Which group a tab is
// in, the order groups are drawn in, and what a row's label still needs to say under its header.
// Foundation only (plus Prompts.swift's Repos), so a plain swiftc script can compile it to test it.

/// The group a tab is listed under: its repo (clones and worktrees of one repo share it), else
/// the folder it's in, else "shell" for a tab with no directory at all.
struct TabGroupID: Hashable {
    let key: String    // RepoKey.key, "dir:" + the folder's path, or "shell"; saved in the folded set
    let name: String   // the header

    static let shell = TabGroupID(key: "shell", name: "shell")

    static func of(cwd: String?, repo: RepoKey?, home: String = NSHomeDirectory()) -> TabGroupID {
        if let repo { return TabGroupID(key: repo.key, name: repo.name) }
        guard let cwd, !cwd.isEmpty else { return .shell }
        let path = (cwd as NSString).standardizingPath
        let name = path == (home as NSString).standardizingPath ? "~" : (path as NSString).lastPathComponent
        return TabGroupID(key: "dir:" + path, name: name)
    }

    /// Reads git config (mtime-cached in Repos); callers keep the answer per cwd.
    static func of(cwd: String?) -> TabGroupID {
        of(cwd: cwd, repo: cwd.flatMap(Repos.key(for:)))
    }
}

/// Where a tab stands, what wants you most first. A group ranks by its most urgent tab's; the row's dot and
/// word, and a folded header's, say it: "needs you", "done", "working…", or nothing.
enum TabUrgency: Int, Comparable {
    case needsYou   // it can't go on without you: a prompt or question on screen, or its last words asked something
    case finished   // the turn ended (or a bell rang) while you were elsewhere, and nothing was asked
    case working
    case none       // finished and seen, or nothing going on

    static func of(needsYou: Bool, working: Bool, attention: Bool) -> TabUrgency {
        needsYou ? .needsYou : working ? .working : attention ? .finished : .none
    }

    /// What a folded header says about the tabs it hides: how many need you, else how many are done and
    /// unseen; "" when it has nothing to say in words (the dot still shows working).
    static func summary(_ tabs: [TabUrgency]) -> String {
        let needs = tabs.filter { $0 == .needsYou }.count, done = tabs.filter { $0 == .finished }.count
        return needs > 0 ? "\(needs) need\(needs == 1 ? "s" : "") you" : done > 0 ? "\(done) done" : ""
    }

    static func < (a: TabUrgency, b: TabUrgency) -> Bool { a.rawValue < b.rawValue }
}

/// The top level of the tab list: tabs you're in the middle of, and the rest.
/// Above both, `filed`: the folders you made, whose tabs stay put whatever they're doing (TabSection.quiet).
/// The rule is SidebarGroup's from before f77c5cc, with its needs input / working / ready
/// groups folded into active: a tab with a prompt up, working, or finished and unseen (straight from the
/// hooks) is active whatever its timestamp; otherwise it's active if anything touched it — a hook
/// event, typing, opening it — in the last 24 hours, and dormant after a day (or a shell nobody
/// has used). Time, not process scanning: it doesn't flicker while a scan catches up. Typing never
/// moves a tab out of active (it only ever refreshes the timestamp), so a busy tab can't flap.
enum TabTier: String, CaseIterable {
    case filed, active, dormant

    /// The header.
    var label: String { self == .filed ? "folders" : rawValue }

    static let activeWindow: TimeInterval = 24 * 60 * 60

    /// Never `.filed`: that is where a tab is listed, not how recently it was used.
    static func of(urgency: TabUrgency, lastActivity: Date?, now: Date = Date()) -> TabTier {
        if urgency != .none { return .active }
        if let t = lastActivity, now.timeIntervalSince(t) < activeWindow { return .active }
        return .dormant
    }

    /// A restored tab whose agent isn't started until the tab is opened: it's dormant, and what
    /// it would run is an agent session. Resuming every tab at launch kept a claude (and its MCP
    /// servers) alive per tab, used or not. Anything else (a dev server, `man ls`) runs as before.
    static func defersRestore(cmd: String?, lastActivity: Date?, now: Date = Date()) -> Bool {
        guard let words = cmd?.split(separator: " ").map(String.init), let first = words.first else { return false }
        let isAgent = ["claude", "clauto", "codex", "agy", "agy-nyc"].contains(first)
            || (first.hasPrefix("CLAUDE_CONFIG_DIR=") && words.dropFirst().first == "claude")
            || (first == "env" && words.contains("claude"))
            || (first == "python3" && words.contains(where: { $0.hasSuffix("/clauto.py") }))
        guard isAgent else { return false }
        return of(urgency: .none, lastActivity: lastActivity, now: now) == .dormant
    }

    /// "claude --resume <id>" (including CLAUDE_CONFIG_DIR= / env -u / clauto prefixes) → the id.
    static func resumedSession(in cmd: String?) -> String? {
        let words = cmd?.split(separator: " ").map(String.init) ?? []
        let isClaude = words.first == "claude" || words.first == "clauto"
            || (words.first?.hasPrefix("CLAUDE_CONFIG_DIR=") == true && words.dropFirst().first == "claude")
            || (words.first == "env" && words.contains("claude"))
        guard isClaude, let i = words.firstIndex(of: "--resume"), i + 1 < words.count,
              words[i + 1].range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil else { return nil }
        return words[i + 1]
    }

    /// Its own key in the folded set: repo groups are saved as "<tier>:<repo key>", never "tier:…".
    var foldKey: String { "tier:" + rawValue }
}

/// One tab as the grouping sees it, taken from `tabs` in manual order.
struct TabGroupMember {
    let id: Int
    let group: TabGroupID
    let urgency: TabUrgency
    let lastActivity: Date?
    let tier: TabTier     // active or dormant, in a folder or not
    var folder: TabGroupID? = nil   // the folder it's in
    var watcher = false   // the project's watcher (Watcher.swift): first in its group, and listed where the project is
}

/// One repo group as drawn under its tier: its tabs in manual order (its watcher first), and the most urgent status
/// among them. A repo can have one under active and another under dormant. Or one folder: all its tabs, the
/// dormant ones last, behind a "3 quiet" line.
struct TabSection: Equatable {
    let tier: TabTier
    let group: TabGroupID
    var ids: [Int]
    var urgency: TabUrgency
    var quiet: Set<Int> = []   // a folder's dormant tabs; always empty for a repo group

    /// In the folded set while a folder's quiet tabs are shown (they're hidden to begin with).
    var quietKey: String { "quiet:" + id }

    /// Unique in the list, and the key it's folded under.
    var id: String { tier.rawValue + ":" + group.key }
}

/// active or dormant, with its repo groups in display order.
struct TabTierSection: Equatable {
    let tier: TabTier
    var repos: [TabSection]

    var count: Int { repos.reduce(0) { $0 + $1.ids.count } }
    var urgency: TabUrgency { repos.map(\.urgency).min() ?? .none }
}

/// The list as it stood when the pointer came onto it. Which tier and repo each tab is under,
/// and the order of repos within each tier, hold still; the order inside a repo group stays live,
/// so a drag can reorder it.
struct TabGroupFreeze: Equatable {
    struct Place: Equatable { let tier: TabTier; let group: TabGroupID; var quiet = false }
    let membership: [Int: Place]
    let order: [String]   // TabSection ids

    init(_ tiers: [TabTierSection]) {
        var m: [Int: Place] = [:]
        for t in tiers { for s in t.repos { for id in s.ids { m[id] = Place(tier: s.tier, group: s.group, quiet: s.quiet.contains(id)) } } }
        membership = m
        order = tiers.flatMap(\.repos).map(\.id)
    }
}

/// How repo groups are ordered under each tier (active / dormant) in the sidebar.
/// Tabs inside a repo group always stay in manual order.
enum TabGroupSort: String, CaseIterable {
    case status   // needs you, then done and unseen, then working, then most recent activity
    case recent   // most recent activity, ignoring status
    case name     // alphabetical by repo or folder name (shell last)
    case manual   // keep current order; new groups append, never automatically resorted

    var label: String {
        switch self {
        case .status: return "Status, then recent"
        case .recent: return "Recent activity"
        case .name:   return "Alphabetical"
        case .manual: return "Don’t resort"
        }
    }
}

enum TabGroups {
    /// The UserDefaults key the group sort mode is saved under.
    static let sortKey = "knife.tabGroupSort"

    static var sort: TabGroupSort {
        get { UserDefaults.standard.string(forKey: sortKey).flatMap(TabGroupSort.init) ?? .status }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: sortKey) }
    }

    /// folders, active, then dormant (an empty one left out). Folders keep your order (`folders`, their group
    /// keys). Under the other two, repo groups are ordered by `sort`:
    /// - `.status`: by TabUrgency (needs you first); within each, most recent first.
    /// - `.recent`: most recent activity first, regardless of urgency.
    /// - `.name`: alphabetical by group name (shell last).
    /// - `.manual`: keeps `pinned` order (so existing groups never jump when status/activity changes
    ///   or a group's first tab closes), appending new groups in order opened.
    /// A project's watcher is always its group's first row, and under active while any other tab of the project is:
    /// quiet for a day is what it does when nothing happens.
    /// Frozen (pointer over list): each tab stays where it was, and those groups keep their order;
    /// a group that only appeared since (a new tab in a new repo) goes after them in its tier.
    static func tiers(_ members: [TabGroupMember],
                      sort: TabGroupSort = .status,
                      pinned: [String] = [],
                      folders: [String] = [],
                      frozen: TabGroupFreeze? = nil) -> [TabTierSection] {
        var byId: [String: TabSection] = [:]
        var latest: [String: Date] = [:]   // a group's most recent activity: the max over its tabs
        var firstSeen: [String] = []
        let live = Set(members.filter { !$0.watcher && $0.tier == .active }.map(\.group))
        for m in members {
            let tier = m.watcher && live.contains(m.group) ? .active : m.tier
            let place = frozen?.membership[m.id]
                ?? m.folder.map { TabGroupFreeze.Place(tier: .filed, group: $0, quiet: m.tier == .dormant) }
                ?? TabGroupFreeze.Place(tier: tier, group: m.group)
            let id = TabSection(tier: place.tier, group: place.group, ids: [], urgency: .none).id
            if var s = byId[id] {
                s.ids.insert(m.id, at: m.watcher ? 0 : s.ids.count)
                s.urgency = min(s.urgency, m.urgency)
                if place.quiet { s.quiet.insert(m.id) }
                byId[id] = s
            } else {
                byId[id] = TabSection(tier: place.tier, group: place.group, ids: [m.id], urgency: m.urgency, quiet: place.quiet ? [m.id] : [])
                firstSeen.append(id)
            }
            if let t = m.lastActivity { latest[id] = max(latest[id] ?? t, t) }
        }
        let ranked: [String]
        switch sort {
        case .status:
            ranked = firstSeen.enumerated().sorted { a, b in
                let ua = byId[a.element]!.urgency, ub = byId[b.element]!.urgency
                if ua != ub { return ua < ub }
                let ta = latest[a.element] ?? .distantPast, tb = latest[b.element] ?? .distantPast
                if ta != tb { return ta > tb }
                return a.offset < b.offset
            }.map(\.element)
        case .recent:
            ranked = firstSeen.enumerated().sorted { a, b in
                let ta = latest[a.element] ?? .distantPast, tb = latest[b.element] ?? .distantPast
                if ta != tb { return ta > tb }
                return a.offset < b.offset
            }.map(\.element)
        case .name:
            ranked = firstSeen.sorted { a, b in
                let ga = byId[a]!.group, gb = byId[b]!.group
                if (ga == .shell) != (gb == .shell) { return gb == .shell }
                let cmp = ga.name.localizedStandardCompare(gb.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return ga.key < gb.key
            }
        case .manual:
            ranked = firstSeen
        }
        let anchor = frozen?.order ?? (sort == .manual ? pinned : [])
        let held = anchor.filter { byId[$0] != nil }
        let heldSet = Set(held)
        let order = held + ranked.filter { !heldSet.contains($0) }
        return TabTier.allCases.compactMap { tier in
            var repos = order.compactMap { byId[$0] }.filter { $0.tier == tier }
            if tier == .filed {
                let at = Dictionary(folders.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
                repos.sort { (at[$0.group.key] ?? .max, $0.id) < (at[$1.group.key] ?? .max, $1.id) }
                for i in repos.indices {
                    let quiet = repos[i].quiet
                    repos[i].ids = repos[i].ids.filter { !quiet.contains($0) } + repos[i].ids.filter(quiet.contains)
                }
            }
            return repos.isEmpty ? nil : TabTierSection(tier: tier, repos: repos)
        }
    }

    /// The old plain-list rule: while nothing is active (or in a folder), the "dormant" header isn't drawn (nor
    /// its fold honored), so a window of idle shells reads as a plain list of repo groups.
    static func showsTierHeaders(_ tiers: [TabTierSection]) -> Bool {
        tiers.contains { $0.tier != .dormant }
    }

    /// What a row says under its group's header. A tab named after its group (a project tab)
    /// drops the name the header already shows: just Claude's chat title, or the name when there
    /// is none. A tab with a name of its own (renamed) keeps "name | context".
    static func label(title: String, context: String?, groupName: String) -> (name: String, context: String?) {
        guard title.caseInsensitiveCompare(groupName) == .orderedSame else { return (title, context) }
        return (context ?? title, nil)
    }

    /// The folded groups, saved one key per line (a path can hold a comma).
    static func folded(_ raw: String) -> Set<String> {
        Set(raw.split(separator: "\n").map(String.init))
    }

    /// The folded set once the active tab has changed from `old` to `new`: whatever hides the new
    /// active tab opens — its group, its folder's quiet tabs, and its tier if that header is drawn — so its row shows
    /// highlighted. Only on a change: a group folded over the active tab stays folded. Nothing
    /// else opens, so no other group moves.
    static func revealing(active new: Int?, previous old: Int?, in tiers: [TabTierSection], folded raw: String) -> String {
        guard let new, new != old,
              let section = tiers.flatMap(\.repos).first(where: { $0.ids.contains(new) }) else { return raw }
        var set = folded(raw)
        var changed = set.remove(section.id) != nil
        if showsTierHeaders(tiers), set.remove(section.tier.foldKey) != nil { changed = true }
        if section.quiet.contains(new), set.insert(section.quietKey).inserted { changed = true }
        return changed ? set.sorted().joined(separator: "\n") : raw
    }

    static func toggledFold(_ key: String, in raw: String) -> String {
        var set = folded(raw)
        if !set.insert(key).inserted { set.remove(key) }
        return set.sorted().joined(separator: "\n")
    }

    /// The UserDefaults key the folded set is saved under.
    static let foldsKey = "knife.foldedTabGroups"

    /// Fold All Groups: every repo group under every tier folded and the tiers open, so the list
    /// is one header per repo with its folded status. The active tab's group folds too, and stays
    /// folded (revealing acts only on a change of tab). Keys of groups not drawn now are kept.
    static func foldingAll(_ tiers: [TabTierSection], folded raw: String) -> String {
        var set = folded(raw).subtracting(TabTier.allCases.map(\.foldKey))
        set.formUnion(tiers.flatMap(\.repos).map(\.id))
        return set.sorted().joined(separator: "\n")
    }

    /// Unfold All Groups: nothing folded, tiers and repo groups alike.
    static let unfoldedAll = ""
}
