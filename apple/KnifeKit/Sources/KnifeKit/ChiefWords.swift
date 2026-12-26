import Foundation

// ─── What the Chief screen says, in words a friend would understand, and what counts as "needs you" ───
// The sidebar, the bottom bar and the screen all count `ChiefSnapshot.asks`, so a "needs you" anywhere
// always leads to something with a sentence and a button.

/// One thing Eddie has to decide.
public struct ChiefAsk: Identifiable, Equatable, Sendable {
    public enum Act: Equatable, Sendable {
        case openTab(Int)
        case openApp(String)
        /// Settles the decision this way (`decision.resolve`).
        case resolve(String)
        /// Answers a phone job's question with this choice.
        case choose(String)
        /// Says yes to exactly what `quote` shows, after Touch ID or his password. / Says no.
        case approve
        case decline
        case chooseProject
        case drop
        case stop
    }

    public struct Choice: Identifiable, Equatable, Sendable {
        public var title: String
        public var act: Act
        public var id: String { title }
        public init(_ title: String, _ act: Act) { self.title = title; self.act = act }
    }

    /// The decision's id, or the question's.
    public var id: String
    public var goalId: String?
    public var conversationId: String?
    public var projectKey: String?
    /// What has to be decided.
    public var sentence: String
    /// What the buttons do.
    public var explains: String
    /// The exact command, question or failure; `isCode` sets it in the code font.
    public var quote: String?
    public var isCode = false
    /// The quote is never cut short: he is saying yes to all of it.
    public var showsAll = false
    /// He can write an answer; `suggestion` is what the field starts with.
    public var takesAnswer = false
    public var suggestion: String?
    /// The first is the main one.
    public var choices: [Choice]
}

/// Agents of his in one folder at the same time: worth knowing, nothing to decide.
public struct ChiefSharedFolder: Identifiable, Equatable, Sendable {
    public struct Tab: Identifiable, Equatable, Sendable {
        public var id: Int
        public var title: String
    }
    public var path: String
    public var tabs: [Tab]
    public var id: String { path }
    public var name: String { (path as NSString).lastPathComponent }
}

/// What Chief has to say on a folder's row in the sidebar.
public struct ChiefFolderNote: Equatable, Sendable {
    public var words: String
    public var needsYou: Bool
    public init(words: String, needsYou: Bool) { self.words = words; self.needsYou = needsYou }
}

/// How Chief is answering. One late answer is not "not running".
public enum ChiefLink: Equatable, Sendable {
    case connecting, running, slow, stuck, off

    public enum Miss: Equatable, Sendable { case refused, noAnswer }

    /// After `count` misses in a row, the last of them `miss`.
    public static func after(_ miss: Miss, count: Int, hadAnswer: Bool) -> ChiefLink {
        if miss == .refused { return .off }
        if count >= 3 { return .stuck }
        return hadAnswer ? .slow : .connecting
    }

    public var isDown: Bool { self == .off || self == .stuck }
}

public enum ChiefWords {
    /// "12 min", "2 h 5 min", "3 days".
    public static func span(_ ms: Double) -> String {
        let min = Int(max(0, ms) / 60_000)
        if min < 1 { return "under a minute" }
        if min < 60 { return "\(min) min" }
        if min < 24 * 60 { return min % 60 == 0 ? "\(min / 60) h" : "\(min / 60) h \(min % 60) min" }
        let days = min / (24 * 60)
        return days == 1 ? "1 day" : "\(days) days"
    }

    public static func short(_ s: String, _ max: Int = 60) -> String {
        let line = s.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return line.count <= max ? line : line.prefix(max - 1).trimmingCharacters(in: .whitespaces) + "…"
    }

    public static func needYou(_ n: Int) -> String { n == 1 ? "1 needs you" : "\(n) need you" }
}

extension ChiefGoal {
    public var isActive: Bool { ["queued", "planning", "running", "verifying"].contains(status) }
    public var isUnderWay: Bool { isActive && status != "queued" }
    public var isFromPhone: Bool { conversationId != nil }
    /// What was asked, in his words.
    public var asked: String { ChiefWords.short(prompt.isEmpty ? title : prompt, 160) }

    /// Where the job stands. `needs_you` without anything to decide is one he set aside.
    public func stateWords(mode: ChiefMode) -> String {
        switch status {
        case "queued": mode == .shadow ? "Waiting until jobs are on" : "Waiting for its turn"
        case "planning": "Getting started"
        case "running": verifyRounds + criticRounds > 0 ? "Fixing what the checks found" : "Working"
        case "verifying": "Checking the work"
        case "done": prUrl == nil ? "Done" : "Done, draft on GitHub"
        case "failed": "Didn’t finish"
        case "cancelled": "Stopped"
        default: "Set aside"
        }
    }
}

extension ChiefAuditEntry {
    /// What happened, for the History list. nil: nothing he would call an event.
    public var words: String? {
        if outcome == "shadow_logged" {
            switch action {
            case "auto_approve": return "Would have allowed a safe step"
            case "auto_reply": return "Would have answered a question"
            case "nudge": return "Would have told a stopped agent to go on"
            case "compact": return "Would have shortened a long conversation"
            case "escalate": return "Saw something that needs you"
            default: return nil
            }
        }
        let failed = outcome == "failed"
        switch action {
        case "auto_approve": return failed ? "Couldn’t allow a safe step" : "Allowed a safe step"
        case "auto_reply": return failed ? "Couldn’t answer a question" : "Answered a question"
        case "nudge": return failed ? "Couldn’t tell a stopped agent to go on" : "Told a stopped agent to go on"
        case "compact": return "Shortened a long conversation"
        case "escalate": return "Asked you"
        case "goal_queued": return "Took a job"
        case "goal_batch_queued": return "Took several jobs"
        case "spawn": return failed ? "Couldn’t start an agent" : "Started an agent on a job"
        case "verify": return failed ? "Ran the checks: they failed" : "Ran the checks: they passed"
        case "critic": return outcome == "blocked" ? "A second agent found problems" : "A second agent reviewed the work"
        case "close": return "Closed the tab of a finished job"
        case "integrate_merge": return "Added a finished job to the combined copy"
        case "integrate_fix": return "Started an agent to make finished jobs fit together"
        case "create_combined_pr": return "Put the combined jobs on GitHub as a draft"
        case "interrupt": return "Stopped an agent"
        case "job_failed": return "A job didn’t finish"
        default: return nil
        }
    }
}

extension ChiefSnapshot {
    private func key(of goal: ChiefGoal?) -> String? {
        guard let goal else { return nil }
        return goal.projectKey ?? projects.first { $0.repoPath == goal.repoPath }?.projectKey
    }

    private func goal(_ id: String?) -> ChiefGoal? { id.flatMap { id in goals.first { $0.id == id } } }

    /// Everything that needs him: only what he can act on here. `titles` are the tabs' names as the sidebar
    /// shows them. Agents sharing a folder are never in it (`sharedFolders`), whatever Chief itself counts.
    public func asks(titles: [Int: String] = [:]) -> [ChiefAsk] {
        questions.map(ask) + decisions.compactMap { $0.status == "open" ? ask($0, titles: titles) : nil }
    }

    /// What the sidebar says on a folder's row; nil when there is nothing to say.
    public func note(for projectKey: String, asks: [ChiefAsk], nowMs: Double) -> ChiefFolderNote? {
        let waiting = asks.filter { $0.projectKey == projectKey }.count
        if waiting > 0 { return ChiefFolderNote(words: ChiefWords.needYou(waiting), needsYou: true) }
        let here = scoped(to: projectKey), jobs = here.goals
        let clashing = sharedFolders().filter { f in here.threads.contains { $0.repoPath == f.path } }.map(\.tabs.count).max()
        if let clashing { return ChiefFolderNote(words: "\(clashing) may clash", needsYou: false) }
        if jobs.contains(where: \.isUnderWay) { return ChiefFolderNote(words: "working", needsYou: false) }
        if let last = jobs.max(by: { $0.updatedAt < $1.updatedAt }), last.status == "failed", nowMs - last.updatedAt < 3_600_000 {
            return ChiefFolderNote(words: "failed", needsYou: false)
        }
        return nil
    }

    private func ask(_ q: ChiefQuestion) -> ChiefAsk {
        let goal = goal(q.goalId)
        let job = goal.map { "“\(ChiefWords.short($0.asked))”" } ?? "a job you gave Chief"
        var ask = ChiefAsk(id: q.messageId, goalId: q.goalId, conversationId: q.conversationId, projectKey: key(of: goal),
                           sentence: q.text, explains: "", choices: [])
        if q.type == "approval" {
            ask.isCode = true
            if let exact = q.exact, !exact.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ask.explains = "This is for \(job). Approving lets its agent do exactly this, once. If you decline, it finishes without it."
                ask.quote = exact
                ask.showsAll = true
                ask.choices = [.init("Approve", .approve), .init("Decline", .decline), .init("Stop the Job", .stop)]
            } else { // nothing to read, so nothing to say yes to
                ask.explains = "This is for \(job). It didn’t say what it would do, so it can’t be approved. If you decline, it finishes without it."
                ask.choices = [.init("Decline", .decline), .init("Stop the Job", .stop)]
            }
        } else {
            ask.explains = "This is for \(job). Your answer goes to its agent; it goes on from there."
            ask.takesAnswer = true
            ask.choices = q.choices.map { .init($0, .choose($0)) }
        }
        return ask
    }

    private func ask(_ d: ChiefDecision, titles: [Int: String]) -> ChiefAsk? {
        let goal = goal(d.goalId), thread = threads.first { $0.id == d.threadId }, spec = d.actionJson
        let project = spec?.projectKey ?? thread?.projectKey ?? key(of: goal)
        let job = "“\(ChiefWords.short(goal?.asked ?? d.title))”"
        var ask = ChiefAsk(id: d.id, goalId: d.goalId, conversationId: goal?.conversationId, projectKey: project,
                           sentence: "", explains: "", choices: [])

        if spec?.type == "retry_integration" {
            let name = projects.first { $0.projectKey == project }?.repoName ?? "this project"
            ask.sentence = d.kind == .collision ? "\(job) doesn’t fit together with other finished work in \(name)"
                : "The finished jobs in \(name) don’t work together yet"
            ask.explains = "Each one works by itself. Open the copy where they are combined, with an agent to sort it out; try again; or leave this job out."
            ask.quote = d.detail
            ask.isCode = true
            ask.choices = [.init("Open the Combined Copy", .resolve("open_worktree"))]
                + (goal == nil ? [] : [.init("Try Again", .resolve("retry_verify"))]) + [.init("Leave It Out", .resolve("dismissed"))]
            return ask
        }

        switch d.kind {
        case .collision:
            return nil
        case .readyToReview:
            ask.sentence = "\(job) is finished and passed its checks"
            ask.explains = "A draft on GitHub lets you look it over; nothing goes live. Closing it keeps the work on this Mac."
            ask.quote = goal?.summary
            ask.choices = [.init("Make a Draft on GitHub", .resolve("approve")), .init("Look at the Work", .resolve("open_worktree")),
                           .init("Close It", .resolve("dismissed"))]
            return ask
        case .verifyFailed:
            let review = d.detail.hasPrefix("Cross-model critic")
            ask.sentence = review ? "\(job) is done, but a second agent found problems" : "\(job) is done, but it doesn’t pass its checks"
            ask.explains = "Open the work to see what is left, or have it checked again. Setting it aside keeps the work on this Mac."
            ask.quote = review ? d.detail.split(separator: "\n").dropFirst().joined(separator: "\n") : d.detail
            ask.isCode = !review
            ask.choices = [.init("Open the Work", .resolve("open_worktree")), .init("Check Again", .resolve("retry_verify")),
                           .init("Set It Aside", .resolve("dismissed"))]
            return ask
        case .productCall where d.threadId == nil:
            guard goal != nil else { return nil }
            ask.sentence = "Which project is \(job) for?"
            ask.explains = "Chief couldn’t tell, so it hasn’t started. It starts when you choose."
            ask.choices = [.init("Choose a Project", .chooseProject), .init("Drop the Job", .drop)]
            return ask
        case .hardStop, .approvalRequired, .circuitBreaker, .productCall:
            break
        }

        // An agent waits in its tab. The prompt may be long gone: ask only while it is really waiting.
        guard let thread, thread.autonomy == .auto, thread.state != .working, thread.state != .done else { return nil }
        let waiting = thread.state == .waitingApproval || thread.state == .waitingInput
        guard waiting || d.kind == .circuitBreaker else { return nil }
        let place: String
        if let tab = thread.knifeTabId {
            ask.choices = [.init("Open the Tab", .openTab(tab))]
            place = "in its tab"
        } else if spec?.appName == "ChatGPT" {
            ask.choices = [.init("Open ChatGPT", .openApp("ChatGPT"))]
            place = "in the ChatGPT app"
        } else { return nil }
        let agent = "The agent in “\(ChiefWords.short(thread.knifeTabId.flatMap { titles[$0] } ?? thread.title))”"
        if d.kind == .circuitBreaker {
            ask.sentence = "\(agent) keeps stopping without getting further"
            ask.explains = "Open its tab and tell it what to do next. Chief leaves it alone until you do."
            return ask
        }
        if !d.detail.hasPrefix("Hard-stop") { ask.quote = d.detail }
        ask.isCode = thread.state == .waitingApproval
        ask.sentence = thread.state == .waitingApproval ? "\(agent) wants your OK to do this" : "\(agent) asks you something"
        ask.explains = "It waits until you answer \(place)."
        if d.kind == .productCall, let type = spec?.type, type == "tab_type" || type == "focus_tab" {
            ask.takesAnswer = true
            ask.suggestion = type == "tab_type" ? d.proposedAction : nil
            ask.explains = ask.suggestion == nil ? "Your answer is typed into its tab."
                : "Chief suggests the answer below. Change it, or send it as it is; it is typed into the tab."
        }
        return ask
    }

    /// The tabs he opened himself, one thread each.
    public func ownTabs(in projectKey: String?) -> [ChiefThread] {
        var seen = Set<Int>()
        return scoped(to: projectKey).threads.filter { t in
            guard let tab = t.knifeTabId, t.goalId == nil, t.state != .done else { return false }
            return seen.insert(tab).inserted
        }
    }

    /// How his own tabs are doing, in one line; "All good" only when none waits, is stuck or shares its files. Nil without tabs.
    public func tabCheck(in projectKey: String?) -> String? {
        let tabs = ownTabs(in: projectKey)
        guard !tabs.isEmpty else { return nil }
        func count(_ states: ChiefThreadState...) -> Int { tabs.filter { states.contains($0.state) }.count }
        let off = [(count(.waitingApproval, .waitingInput), "waiting for you"), (count(.stalled), "stuck"), (count(.rateLimited), "waiting for a usage limit")]
        let words = ([(count(.working), "working")] + off + [(count(.idle), "idle")]).filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
        let clash = sharedFolders().contains { f in tabs.contains { $0.repoPath == f.path } }
        return clash || off.contains { $0.0 > 0 } ? words : "All good: " + words
    }

    /// His tabs whose agents are at work in the same project's files right now. A folder without git (`dir:`) is where
    /// unrelated chats start, not files they share.
    public func sharedFolders(titles: [Int: String] = [:]) -> [ChiefSharedFolder] {
        let busy = threads.filter {
            $0.knifeTabId != nil && $0.repoPath != nil && !($0.projectKey ?? "").hasPrefix("dir:") && ($0.state == .working || $0.state == .waitingApproval)
        }
        return Dictionary(grouping: busy) { $0.repoPath! }.compactMap { path, threads in
            var seen = Set<Int>()
            let tabs = threads.filter { seen.insert($0.knifeTabId!).inserted }
                .map { ChiefSharedFolder.Tab(id: $0.knifeTabId!, title: ChiefWords.short(titles[$0.knifeTabId!] ?? $0.title, 40)) }
                .sorted { $0.id < $1.id }
            return tabs.count > 1 ? ChiefSharedFolder(path: path, tabs: tabs) : nil
        }
        .sorted { $0.path < $1.path }
    }
}
