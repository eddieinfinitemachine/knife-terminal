import Foundation
import KnifeKit

/// What is true about a thread right now, and how to say it. Derived, never stored: from the thread and messages
/// iCloud has, and from what is still on this iPhone.
enum TalkStatus: Equatable {
    case holding                       // the undo window
    case sending
    case offline, trouble, signedOut   // still on this iPhone
    case sent                          // in iCloud, no Mac yet
    case nobody(mac: String?)          // the same, for too long
    case working(mac: String)
    case asleep(mac: String)
    case waiting(mac: String)          // he chose to wait for the MacBook
    case switching, stopping
    case question, approval
    case done, failed, stopped

    /// After this long without a Mac, say so.
    static let patience: TimeInterval = 90

    struct Phone: Equatable { var online = true, signedIn = true, trouble = false }

    static func of(_ t: TalkThread, in s: SavedState, phone: Phone = Phone(), now: Date) -> TalkStatus {
        if let item = s.pendingMessage(in: t.id) {
            if item.isHeld(now) { return .holding }
            if !phone.signedIn { return .signedOut }
            if !phone.online { return .offline }
            return phone.trouble ? .trouble : .sending
        }
        let all = s.messages(in: t.id)
        let mac = name(of: t.machine, in: s)
        if Transcript.openAsk(all, thread: t)?.kind == .approval { return .approval }
        if Transcript.openAsk(all, thread: t) != nil { return .question }

        // Something he said that Chief has not answered yet outranks the state from before it.
        let theirs = all.last { $0.role == .chief }?.createdAt ?? .distantPast
        if let mine = all.last(where: { $0.role == .you }), mine.createdAt > theirs, t.state != .waiting, !Self.stopped(t, by: mine) {
            if mine.kind == .command, mine.payload.command == "stop" { return .stopping }
            guard let by = mine.claimedBy else {
                if now.timeIntervalSince(mine.createdAt) < patience { return mine.kind == .command ? .switching : .sent }
                return t.isStalled(now: now) ? .asleep(mac: mac) : .nobody(mac: t.machine == nil ? nil : mac)
            }
            if mine.kind == .command { return .switching }
            return t.isStalled(now: now) ? .asleep(mac: mac) : .working(mac: name(of: by, in: s))
        }
        switch t.state {
        case .sent: return now.timeIntervalSince(t.createdAt) < patience ? .sent : .nobody(mac: nil)
        case .working: return t.isStalled(now: now) ? .asleep(mac: mac) : .working(mac: mac)
        case .needsYou: return .question
        case .waiting: return .waiting(mac: s.machines.values.first { $0.role == .primary }?.displayName ?? "MacBook")
        case .done: return .done
        case .failed: return .failed
        case .stopped: return .stopped
        }
    }

    /// His stop went through. The claim counts as well as the time: the Mac's clock may be a little behind the phone's.
    private static func stopped(_ t: TalkThread, by m: TalkMessage) -> Bool {
        t.state == .stopped && m.payload.command == "stop" && (m.claimedBy != nil || t.updatedAt >= m.createdAt)
    }

    static func name(of machine: String?, in s: SavedState) -> String {
        machine.flatMap { s.machines[$0]?.displayName } ?? "your Mac"
    }

    enum Section: Int, CaseIterable { case needsYou, working, earlier }
    var section: Section {
        switch self {
        case .question, .approval: return .needsYou
        case .done, .failed, .stopped: return .earlier
        default: return .working
        }
    }

    /// In a list row.
    var short: String {
        switch self {
        case .holding, .sending: return "Sending"
        case .offline, .trouble, .signedOut: return "Not sent yet"
        case .sent: return "Waiting for a Mac"
        case .nobody: return "Not picked up yet"
        case .working(let mac): return "Working on \(mac)"
        case .asleep(let mac): return "\(Self.capital(mac)) is asleep"
        case .waiting(let mac): return "Waiting for \(mac)"
        case .switching: return "Switching"
        case .stopping: return "Stopping"
        case .question: return "Has a question"
        case .approval: return "Needs your approval"
        case .done: return "Done"
        case .failed: return "Didn’t work"
        case .stopped: return "Stopped"
        }
    }

    /// Where there is room: what is happening, and what to expect or do.
    var full: String {
        switch self {
        case .holding, .sending: return "Sending…"
        case .offline: return "You’re offline. This sends when you’re back."
        case .trouble: return "iCloud isn’t answering. This sends as soon as it does."
        case .signedOut: return "This iPhone isn’t signed in to iCloud. This sends once it is."
        case .sent: return "Sent. Waiting for a Mac."
        case .nobody(nil): return "No Mac has picked this up yet. It starts when one is awake and Knife is taking phone requests."
        case .nobody(let mac?): return "\(Self.capital(mac)) hasn’t picked this up yet. It starts when it’s awake."
        case .working(let mac): return "Working on \(mac)"
        case .asleep(let mac): return "\(Self.capital(mac)) went to sleep. It will carry on when it wakes."
        case .waiting(let mac): return "Waiting for \(mac) to wake up."
        case .switching: return "Switching…"
        case .stopping: return "Stopping…"
        case .question: return "Waiting for your answer"
        case .approval: return "Waiting for your approval"
        case .done: return "Done"
        case .failed: return "This didn’t work. Say what to change, or try it again."
        case .stopped: return "Stopped. Say something to carry on."
        }
    }

    /// Never the only signal: always next to `short` or `full`.
    var symbol: String {
        switch self {
        case .holding, .sending, .sent: return "arrow.up.circle"
        case .offline, .trouble, .signedOut: return "icloud.slash"
        case .nobody, .waiting: return "clock"
        case .working, .switching, .stopping: return "circle.dotted"
        case .asleep: return "moon"
        case .question: return "questionmark.circle"
        case .approval: return "hand.raised"
        case .done: return "checkmark.circle"
        case .failed: return "exclamationmark.triangle"
        case .stopped: return "stop.circle"
        }
    }

    var needsYou: Bool { section == .needsYou }
    /// A Mac has it, or is about to.
    var canStop: Bool {
        switch self {
        case .working, .asleep, .sent, .nobody, .waiting, .switching, .question, .approval: return true
        default: return false
        }
    }

    private static func capital(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }
}
