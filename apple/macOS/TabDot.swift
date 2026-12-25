import Foundation

// The zach style's status dot for a tab row (UserStyle.zachDots), and a folded group's.
// Foundation only (plus BackgroundWork.swift), so a plain swiftc script can compile it to test it.

/// What a row's dot says. Declared loudest first: a folded header shows its loudest tab's.
enum TabDot: Int, Comparable {
    case needsInput        // bright green, 8 pt: waiting for you (or finished while you were elsewhere); the only green
    case working           // blue, pulsing
    case backgroundAgents  // drawn as working (blue, pulsing): sub-agents still running after the turn ended
    case backgroundShell   // yellow: a background shell command still running (the row's help lists them)
    case idle              // grey, filled: an agent tab with nothing going on
    case dormant           // a 1 pt grey ring: an agent tab not touched in a day
    case none              // a plain shell: no dot

    static func < (a: TabDot, b: TabDot) -> Bool { a.rawValue < b.rawValue }

    /// - needsInput: the tab's attention flag or a needs-input status.
    /// - working: the working flag or a working status.
    /// - dormant: listed under the dormant tier.
    /// - agent: the tab runs (or has run) an agent; false for a plain shell.
    /// Needs input wins; background agents win over working (the turn is the sub-agents' now);
    /// a background shell command shows on an otherwise idle or dormant tab, and on a plain shell.
    static func of(needsInput: Bool, working: Bool, dormant: Bool, agent: Bool, background: BackgroundWork) -> TabDot {
        if needsInput { return .needsInput }
        if background.agents > 0 { return .backgroundAgents }
        if working { return .working }
        if !background.commands.isEmpty { return .backgroundShell }
        if !agent { return .none }
        return dormant ? .dormant : .idle
    }

    /// A folded group's dot: its loudest tab's among needs input > working > background > idle.
    /// Dormant rings and plain shells don't carry up to a header.
    static func header(_ dots: [TabDot]) -> TabDot {
        let loudest = dots.min() ?? .none
        return loudest <= .idle ? loudest : .none
    }

    /// The row's tooltip line for what's left running; nil when nothing is.
    static func backgroundHelp(_ b: BackgroundWork) -> String? {
        var parts: [String] = []
        if b.agents > 0 { parts.append(b.agents == 1 ? "1 sub-agent" : "\(b.agents) sub-agents") }
        parts += b.commands
        switch parts.count {
        case 0: return nil
        case 1: return "Still running in the background: " + parts[0]
        default: return "Still running in the background:\n" + parts.joined(separator: "\n")
        }
    }
}
