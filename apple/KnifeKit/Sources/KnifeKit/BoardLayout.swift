import Foundation

// ─── The session board's arrangement: whose move it is, in what order, and holding still ───
// The board groups its cards by whose move it is. Plain values in, plain values out, so the
// rules are tested here; the Mac's BoardView only feeds them its tabs.

/// A board section, in the order they're drawn.
public enum BoardSection: Int, CaseIterable, Sendable, Comparable {
    case waiting    // the person's move: a prompt on screen, or the agent asked something
    case working    // the agent's move: mid-turn
    case finished   // nobody's: the turn ended, nothing asked

    public static func < (a: BoardSection, b: BoardSection) -> Bool { a.rawValue < b.rawValue }

    /// A card's live section. `ask`: the recap asks something that still describes the
    /// transcript's end (see BoardLayout.currentAsk). A prompt on screen wins over working:
    /// the turn can't go on until it's answered.
    public static func of(needsInput: Bool, ask: Bool, working: Bool) -> BoardSection {
        if needsInput || ask { return .waiting }
        return working ? .working : .finished
    }
}

public enum BoardLayout {
    /// Section → tab ids, top to bottom.
    public typealias Arrangement = [BoardSection: [Int]]

    /// One card as the arrangement sees it.
    public struct Card: Equatable, Sendable {
        public var id: Int
        public var section: BoardSection
        public var unread: Bool   // finished and not looked at yet ("ready")
        public init(id: Int, section: BoardSection, unread: Bool = false) {
            self.id = id; self.section = section; self.unread = unread
        }
    }

    /// The recap's ask while it still describes the transcript's end (written for its last
    /// message) and the agent isn't mid-turn again; nil for none.
    public static func currentAsk(waiting: String?, current: Bool, working: Bool) -> String? {
        guard let waiting, !waiting.isEmpty, current, !working else { return nil }
        return waiting
    }

    /// The live arrangement: each section keeps the given (sidebar) order, except that in
    /// `finished` the cards nobody has looked at yet come first. Empty sections are left out.
    public static func arrange(_ cards: [Card]) -> Arrangement {
        var out: Arrangement = [:]
        for s in BoardSection.allCases {
            var ids = cards.filter { $0.section == s }
            if s == .finished { ids = ids.filter(\.unread) + ids.filter { !$0.unread } }
            if !ids.isEmpty { out[s] = ids.map(\.id) }
        }
        return out
    }

    /// What to show while the board holds still: every card still there keeps the section and
    /// place it had when the freeze began, cards that are gone drop out, and cards new since then
    /// go at the end of their live section (in live order).
    public static func frozen(_ frozen: Arrangement, live: Arrangement) -> Arrangement {
        let alive = Set(live.values.joined())
        let held = Set(frozen.values.joined())
        var out: Arrangement = [:]
        for s in BoardSection.allCases {
            let ids = (frozen[s] ?? []).filter(alive.contains) + (live[s] ?? []).filter { !held.contains($0) }
            if !ids.isEmpty { out[s] = ids }
        }
        return out
    }

    /// How many cards are out of place in `shown` against `live`: those in another section, plus,
    /// within a section, the fewest that would have to move to put the rest in live order.
    /// 0 when the two arrangements are the same.
    public static func moved(shown: Arrangement, live: Arrangement) -> Int {
        var where_: [Int: (BoardSection, Int)] = [:]
        for (s, ids) in live { for (i, id) in ids.enumerated() { where_[id] = (s, i) } }
        var count = 0
        for (s, ids) in shown {
            var order: [Int] = []   // live positions of the cards that stayed in this section, in shown order
            for id in ids {
                guard let (ls, i) = where_[id] else { continue }   // gone from live: nothing to move
                if ls == s { order.append(i) } else { count += 1 }
            }
            count += order.count - longestIncreasing(order)
        }
        return count
    }

    /// Length of the longest strictly increasing subsequence (patience sorting).
    private static func longestIncreasing(_ xs: [Int]) -> Int {
        var tails: [Int] = []
        for x in xs {
            var lo = 0, hi = tails.count
            while lo < hi { let m = (lo + hi) / 2; if tails[m] < x { lo = m + 1 } else { hi = m } }
            if lo == tails.count { tails.append(x) } else { tails[lo] = x }
        }
        return tails.count
    }

    /// How long ago, in the board's few characters: "now" under a minute, then "4m", "2h", "3d".
    /// A date in the future (clock skew) reads as "now".
    public static func age(_ date: Date, now: Date = Date()) -> String {
        let s = Int(now.timeIntervalSince(date))
        if s < 60 { return "now" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86_400 { return "\(s / 3600)h" }
        return "\(s / 86_400)d"
    }
}
