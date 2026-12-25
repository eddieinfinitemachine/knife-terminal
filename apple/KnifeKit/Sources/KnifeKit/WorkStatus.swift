import Foundation

// ─── A tab's written status: whose move it is, in one word ───
// The sidebar shows it beside the dot and the user can pick another. Hooks move it automatically;
// a pick holds until the next automatic move. Plain values in and out, so the rules are tested here.

/// In the order the menu lists them.
public enum WorkStatus: String, CaseIterable, Codable, Sendable {
    case needs     // blocked on the user: a question, a permission prompt, an error or limit
    case review    // the turn finished; the user hasn't looked yet
    case working   // a turn is running (the agent or its sub-agents)
    case done      // the user says so
    case idle      // nothing going on; where a new tab starts

    /// What moves the word without the user picking one.
    public enum Event: Equatable, Sendable {
        case turnStarted        // any working hook: a prompt, a tool call, a sub-agent
        case turnFinished       // the Stop finish, sub-agents included
        case needsYou           // a question, a permission prompt or elicitation, a StopFailure
        case interrupted        // Esc / ^C mid-turn: no Stop hook follows
        case picked(WorkStatus) // the user chose one
        case restored(String?)  // session.json's saved value

        /// The event a hook outside the working set brings (Stop has its own finish). Claude's
        /// `idle_prompt` is the "still waiting" nag after a finished turn and SessionEnd is no
        /// turn at all: neither moves the word, so review stays review.
        public static func attention(_ type: String) -> Event? {
            type == "idle_prompt" || type == "SessionEnd" || type == "Stop" ? nil : .needsYou
        }
    }

    /// Each event names its status outright: a manual pick holds only until the next one, and
    /// live work always reads as working.
    public func after(_ event: Event) -> WorkStatus {
        switch event {
        case .turnStarted: return .working
        case .turnFinished: return .review
        case .needsYou: return .needs
        case .interrupted: return .idle
        case .picked(let s): return s
        case .restored(let saved): return WorkStatus(saved: saved)
        }
    }

    /// A saved value: missing or unknown (files written before it existed) is idle, and so is
    /// working, because the agent restarts idle after a relaunch.
    public init(saved: String?) {
        let s = saved.flatMap(WorkStatus.init(rawValue:)) ?? .idle
        self = s == .working ? .idle : s
    }

    /// One line for the word's tooltip.
    public var meaning: String {
        switch self {
        case .needs: return "Blocked on you: a question, a permission prompt or an error"
        case .review: return "Finished; waiting for you to look"
        case .working: return "A turn is running"
        case .done: return "Marked done"
        case .idle: return "Nothing going on"
        }
    }
}
