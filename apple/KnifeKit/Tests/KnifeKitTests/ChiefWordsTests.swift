import XCTest
@testable import KnifeKit

final class ChiefWordsTests: XCTestCase {
    private func tab(_ id: String, tab: Int?, state: ChiefThreadState, folder: String = "/code/site") -> ChiefThread {
        ChiefThread(id: id, runtime: .claude, host: tab == nil ? "standalone" : "knife-tab", nativeId: id, knifeTabId: tab,
                    projectKey: "p", repoPath: folder, title: "site-\(id)", state: state)
    }

    private let job = ChiefGoal(id: "g", title: "t", prompt: "Fix the date filter\nand test it", projectKey: "p", status: "needs_you", summary: "Moved the filter.")

    func testHundredsOfFolderAlertsAreNeverSomethingToDecide() {
        let threads = [tab("a", tab: 1, state: .waitingInput), tab("b", tab: 2, state: .waitingInput)]
        let alerts = (0..<376).map {
            ChiefDecision(id: "c\($0)", threadId: $0 % 2 == 0 ? "a" : nil, kind: .collision, title: "Checkout collision in site", detail: "…",
                          actionJson: $0 % 3 == 0 ? nil : ChiefActionSpec(type: "focus_tab", tabId: 1, dir: "/code/site", projectKey: "p"))
        }
        let snap = ChiefSnapshot(threads: threads, decisions: alerts)
        XCTAssertEqual(snap.asks(), [])
        XCTAssertNil(snap.note(for: "p", asks: snap.asks(), nowMs: 0))
    }

    func testEveryKindOfAskHasASentenceAnExplanationAndAButtonInPlainWords() {
        let threads = [tab("ok", tab: 1, state: .waitingApproval), tab("q", tab: 2, state: .waitingInput), tab("stop", tab: 3, state: .idle),
                       tab("gpt", tab: nil, state: .waitingApproval)]
        let decisions = [
            ChiefDecision(id: "1", threadId: "ok", kind: .hardStop, title: "x — hard stop", detail: "vercel --prod", actionJson: .init(type: "tab_key", tabId: 1, keys: "enter")),
            ChiefDecision(id: "2", threadId: "q", kind: .productCall, title: "x", detail: "Blue or green?", proposedAction: "Green", actionJson: .init(type: "tab_type", tabId: 2, text: "Green")),
            ChiefDecision(id: "3", threadId: "stop", kind: .circuitBreaker, title: "x", detail: "Circuit breaker: 3 nudges", actionJson: .init(type: "focus_tab", tabId: 3)),
            ChiefDecision(id: "4", threadId: "gpt", kind: .approvalRequired, title: "x", detail: "rm -r build", actionJson: .init(type: "open_app", appName: "ChatGPT")),
            ChiefDecision(id: "5", goalId: "g", kind: .readyToReview, title: "x", detail: "x", actionJson: .init(type: "create_pr", dir: "/w")),
            ChiefDecision(id: "6", goalId: "g", kind: .verifyFailed, title: "x", detail: "2 tests failed", actionJson: .init(type: "retry_verify", dir: "/w")),
            ChiefDecision(id: "7", goalId: "g", kind: .collision, title: "x", detail: "filter.ts", actionJson: .init(type: "retry_integration", dir: "/w", projectKey: "p")),
            ChiefDecision(id: "8", goalId: "g", kind: .verifyFailed, title: "x", detail: "build failed", actionJson: .init(type: "retry_integration", dir: "/w", projectKey: "p")),
            ChiefDecision(id: "9", goalId: "g", kind: .productCall, title: "x", detail: "x"),
        ]
        let questions = [ChiefQuestion(goalId: "g", conversationId: "c", messageId: "m1", text: "Which colour?", choices: ["Blue", "Green"]),
                         ChiefQuestion(goalId: "g", conversationId: "c", messageId: "m2", type: "approval", text: "Send this email?", exact: "To: Joe")]
        let snap = ChiefSnapshot(goals: [job], threads: threads, decisions: decisions, questions: questions)
        let asks = snap.asks(titles: [1: "Sales page"])
        XCTAssertEqual(asks.map(\.id), ["m1", "m2", "1", "2", "3", "4", "5", "6", "7", "8", "9"])
        for ask in asks {
            XCTAssertFalse(ask.sentence.isEmpty || ask.explains.isEmpty || ask.choices.isEmpty, ask.id)
            XCTAssertNotNil(ask.projectKey, ask.id)
            assertPlain(ask.sentence, ask.explains, ask.choices.map(\.title).joined(separator: " "))
        }
        XCTAssertEqual(asks[1].choices.map(\.act), [.approve, .decline, .stop])
        XCTAssertEqual(asks[1].quote, "To: Joe")
        XCTAssertTrue(asks[1].showsAll, "he is never asked to approve text that is cut short")
        XCTAssertEqual(asks[2].sentence, "The agent in “Sales page” wants your OK to do this")
        XCTAssertEqual(asks[2].choices, [.init("Open the Tab", .openTab(1))])
        XCTAssertEqual(asks[3].suggestion, "Green")
        XCTAssertEqual(asks[6].sentence, "“Fix the date filter” is finished and passed its checks")
        XCTAssertEqual(snap.note(for: "p", asks: asks, nowMs: 0), .init(words: "11 need you", needsYou: true))
        XCTAssertNil(snap.note(for: "other", asks: asks, nowMs: 0))
    }

    func testAnApprovalWithoutItsTextCanOnlyBeDeclined() {
        for exact in [nil, "", " \n"] {
            let q = ChiefQuestion(goalId: "g", conversationId: "c", messageId: "m", type: "approval", text: "Send this email?", exact: exact)
            XCTAssertEqual(ChiefSnapshot(goals: [job], questions: [q]).asks()[0].choices.map(\.act), [.decline, .stop])
        }
    }

    func testAnAskIsGoneWhenItsPromptIs() {
        let d = ChiefDecision(id: "1", threadId: "a", kind: .hardStop, title: "x", detail: "vercel --prod", actionJson: .init(type: "tab_key", tabId: 1))
        func asks(_ t: ChiefThread?) -> Int { ChiefSnapshot(threads: t.map { [$0] } ?? [], decisions: [d]).asks().count }
        XCTAssertEqual(asks(tab("a", tab: 1, state: .waitingApproval)), 1)
        XCTAssertEqual(asks(tab("a", tab: 1, state: .working)), 0)
        XCTAssertEqual(asks(tab("a", tab: 1, state: .idle)), 0)
        XCTAssertEqual(asks(tab("a", tab: nil, state: .waitingApproval)), 0) // nowhere to send him
        XCTAssertEqual(asks(nil), 0)
    }

    func testAJobFoundByFolderBelongsToItsProject() {
        var phone = job
        phone.projectKey = nil; phone.repoPath = "/code/site"; phone.conversationId = "c"
        let snap = ChiefSnapshot(projects: [.init(projectKey: "p", repoPath: "/code/site", repoName: "site")], goals: [phone],
                                 questions: [.init(goalId: "g", conversationId: "c", messageId: "m", text: "?")])
        XCTAssertEqual(snap.asks().map(\.projectKey), ["p"])
    }

    func testTheFolderRowSaysWorkingThenFailedForAnHour() {
        func note(_ status: String, _ agoMin: Double) -> ChiefFolderNote? {
            var g = job; g.status = status; g.updatedAt = 10_000_000 - agoMin * 60_000
            var old = job; old.id = "old"; old.status = "failed"; old.updatedAt = 1
            return ChiefSnapshot(goals: [old, g]).note(for: "p", asks: [], nowMs: 10_000_000)
        }
        XCTAssertEqual(note("running", 50), .init(words: "working", needsYou: false))
        XCTAssertEqual(note("failed", 5), .init(words: "failed", needsYou: false))
        XCTAssertNil(note("failed", 61))
        XCTAssertNil(note("done", 5))
        XCTAssertNil(note("queued", 5))
    }

    func testSharedFoldersNameTabsThatAreWorkingTogether() {
        let snap = ChiefSnapshot(threads: [
            tab("a", tab: 1, state: .working), tab("b", tab: 2, state: .working), tab("b2", tab: 2, state: .working),
            tab("idle", tab: 3, state: .idle), tab("outside", tab: nil, state: .working), tab("other", tab: 4, state: .working, folder: "/code/other"),
        ])
        XCTAssertEqual(snap.sharedFolders(titles: [1: "Sales"]).map(\.tabs), [[.init(id: 1, title: "Sales"), .init(id: 2, title: "site-b")]])
        XCTAssertEqual(snap.sharedFolders().first?.name, "site")
    }

    func testHisOwnTabsAreAllGoodOrSayWhatIsOff() {
        func check(_ t: [ChiefThread]) -> String? { ChiefSnapshot(threads: t).tabCheck(in: "p") }
        func note(_ t: [ChiefThread]) -> ChiefFolderNote? { ChiefSnapshot(threads: t).note(for: "p", asks: [], nowMs: 0) }
        let one = tab("a", tab: 1, state: .working), idle = tab("b", tab: 2, state: .idle), other = tab("c", tab: 3, state: .working)
        XCTAssertNil(check([]))
        XCTAssertNil(check([tab("d", tab: 4, state: .done), tab("e", tab: nil, state: .working)]))
        XCTAssertEqual(check([one, one, idle]), "All good: 1 working, 1 idle") // a tab counts once
        XCTAssertNil(note([one, idle]))
        XCTAssertEqual(check([one, idle, other]), "2 working, 1 idle")
        XCTAssertEqual(note([one, idle, other]), .init(words: "2 may clash", needsYou: false))
        XCTAssertEqual(check([one, tab("s", tab: 5, state: .stalled), tab("w", tab: 6, state: .waitingApproval, folder: "/code/x")]), "1 working, 1 waiting for you, 1 stuck")
        let chats = [one, other].map { t in var t = t; t.projectKey = "dir:/tmp/chats"; return t } // no shared files there
        XCTAssertEqual(ChiefSnapshot(threads: chats).tabCheck(in: "dir:/tmp/chats"), "All good: 2 working")
    }

    func testOneLateAnswerIsNotOff() {
        XCTAssertEqual(ChiefLink.after(.noAnswer, count: 1, hadAnswer: true), .slow)
        XCTAssertEqual(ChiefLink.after(.noAnswer, count: 2, hadAnswer: true), .slow)
        XCTAssertEqual(ChiefLink.after(.noAnswer, count: 3, hadAnswer: true), .stuck)
        XCTAssertEqual(ChiefLink.after(.noAnswer, count: 1, hadAnswer: false), .connecting)
        XCTAssertEqual(ChiefLink.after(.refused, count: 1, hadAnswer: true), .off)
    }

    func testStatesHistoryAndTimesArePlain() {
        XCTAssertEqual([0, 59, 60, 125, 24 * 60, 50 * 60].map { ChiefWords.span(Double($0) * 60_000) },
                       ["under a minute", "59 min", "1 h", "2 h 5 min", "1 day", "2 days"])
        for status in ["queued", "planning", "running", "verifying", "needs_you", "done", "failed", "cancelled"] {
            var g = job; g.status = status
            assertPlain(g.stateWords(mode: .jobs), g.stateWords(mode: .shadow))
        }
        for action in ["auto_approve", "auto_reply", "nudge", "compact", "escalate", "goal_queued", "goal_batch_queued", "spawn", "verify", "critic",
                       "close", "integrate_merge", "integrate_fix", "create_combined_pr", "interrupt", "job_failed", "collision_pause"] {
            for outcome in ["applied", "failed", "blocked", "shadow_logged"] {
                assertPlain(ChiefAuditEntry(id: 1, ts: 0, mode: .jobs, action: action, reason: "", outcome: outcome).words ?? "")
            }
        }
    }

    private func assertPlain(_ texts: String..., file: StaticString = #filePath, line: UInt = #line) {
        let banned = ["daemon", "spawn", "worktree", "checkout", "collision", "orchestrator", "shadow", "integrat", "autopilot", "thread", "hard stop", "hard-stop", "critic", "verify"]
        for t in texts { for w in banned { XCTAssertFalse(t.lowercased().contains(w), "“\(t)” says \(w)", file: file, line: line) } }
    }
}
