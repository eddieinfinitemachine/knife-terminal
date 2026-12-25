import XCTest
@testable import KnifeKit

final class ChiefModelsTests: XCTestCase {
    func testSnapshotDecoding() throws {
        let json = """
        {
          "version": 1,
          "ts": 1700000000000,
          "mode": "shadow",
          "knifeConnected": true,
          "maxConcurrentSpawned": 4,
          "activeSpawnedCount": 1,
          "focusedTabId": 7,
          "knifeAppActive": true,
          "goals": [{
            "id": "goal_1",
            "title": "Fix lint",
            "prompt": "Fix lint and verify",
            "repoPath": "/Users/eddie/Code/active/demo",
            "preferredRuntime": "codex",
            "verifyCmd": "pnpm test",
            "allowAutoMerge": false,
            "verifyRounds": 0,
            "criticRounds": 0,
            "status": "running",
            "summary": null,
            "prUrl": null,
            "createdAt": 1700000000000,
            "updatedAt": 1700000000000
          }],
          "threads": [{
            "id": "local:claude:s1",
            "nodeId": "local",
            "runtime": "claude",
            "host": "knife-tab",
            "nativeId": "s1",
            "claudeConfigDir": null,
            "knifeTabId": 7,
            "goalId": "goal_1",
            "repoPath": "/Users/eddie/Code/active/demo",
            "gitBranch": "chief/fix-lint",
            "title": "demo",
            "state": "waiting_approval",
            "autonomy": "auto",
            "isFocused": true,
            "focusReleasedAt": null,
            "nudgeCount": 0,
            "autoTurnCount": 1,
            "lastChangeAt": 1700000000000,
            "lastSummary": "Running tests",
            "spawnedByChief": true,
            "updatedAt": 1700000000000
          }],
          "decisions": [{
            "id": "dec_1",
            "threadId": "local:claude:s1",
            "goalId": "goal_1",
            "kind": "hard_stop",
            "title": "Prod deploy blocked",
            "detail": "vercel --prod",
            "proposedAction": "vercel --prod",
            "actionJson": {"type": "tab_key", "tabId": 7, "keys": "enter"},
            "provenance": "hard_stop",
            "status": "open",
            "resolution": null,
            "createdAt": 1700000000000,
            "resolvedAt": null
          }],
          "recentAudit": [{
            "id": 1,
            "ts": 1700000000000,
            "mode": "shadow",
            "actionKey": "k1",
            "threadId": "local:claude:s1",
            "goalId": "goal_1",
            "action": "auto_approve",
            "reason": "Safe local test",
            "outcome": "shadow_logged"
          }]
        }
        """.data(using: .utf8)!

        let snap = try JSONDecoder().decode(ChiefSnapshot.self, from: json)
        XCTAssertEqual(snap.mode, .shadow)
        XCTAssertEqual(snap.threads.count, 1)
        XCTAssertEqual(snap.threads[0].runtime, .claude)
        XCTAssertEqual(snap.decisions[0].kind, .hardStop)
        XCTAssertEqual(snap.decisions[0].actionJson?.tabId, 7)
    }

    func testChiefFreezePreservesOrderAndAppendsNewItems() {
        let held = ["dec_2", "dec_1", "dec_gone"]
        let live = ["dec_3", "dec_1", "dec_2"]
        XCTAssertEqual(ChiefFreeze.frozen(held: held, live: live), ["dec_2", "dec_1", "dec_3"])
    }

    func testAutoAnswerSuppressionMatrix() {
        let now: Double = 500_000
        let autoUnfocused = ChiefThread(
            id: "t1", runtime: .claude, host: "knife-tab", nativeId: "s1",
            knifeTabId: 1, title: "a", state: .waitingInput, autonomy: .auto,
            isFocused: false, focusReleasedAt: 100_000
        )
        let focused = ChiefThread(
            id: "t2", runtime: .claude, host: "knife-tab", nativeId: "s2",
            knifeTabId: 2, title: "b", state: .waitingInput, autonomy: .auto,
            isFocused: true
        )
        let handsOff = ChiefThread(
            id: "t3", runtime: .claude, host: "knife-tab", nativeId: "s3",
            knifeTabId: 3, title: "c", state: .waitingInput, autonomy: .handsOff,
            isFocused: false
        )
        let escalatedDecision = ChiefDecision(
            id: "d1", threadId: "t1", kind: .hardStop, title: "stop", detail: "deploy"
        )

        // Offline -> never suppress
        let liveSnap = ChiefSnapshot(mode: .live, threads: [autoUnfocused, focused, handsOff])
        XCTAssertFalse(ChiefFreeze.shouldSuppressAutoAnswer(tabId: 1, connected: false, snapshot: liveSnap, nowMs: now))

        // Live mode -> suppress unfocused auto & handsOff, do NOT suppress actively focused auto
        XCTAssertTrue(ChiefFreeze.shouldSuppressAutoAnswer(tabId: 1, connected: true, snapshot: liveSnap, nowMs: now))
        XCTAssertFalse(ChiefFreeze.shouldSuppressAutoAnswer(tabId: 2, connected: true, snapshot: liveSnap, nowMs: now))
        XCTAssertTrue(ChiefFreeze.shouldSuppressAutoAnswer(tabId: 3, connected: true, snapshot: liveSnap, nowMs: now))

        // Shadow mode -> suppress handsOff & open decision, leave normal auto tabs untouched
        let shadowSnap = ChiefSnapshot(mode: .shadow, threads: [autoUnfocused, focused, handsOff], decisions: [escalatedDecision])
        XCTAssertTrue(ChiefFreeze.shouldSuppressAutoAnswer(tabId: 1, connected: true, snapshot: shadowSnap, nowMs: now))
        XCTAssertFalse(ChiefFreeze.shouldSuppressAutoAnswer(tabId: 2, connected: true, snapshot: shadowSnap, nowMs: now))
        XCTAssertTrue(ChiefFreeze.shouldSuppressAutoAnswer(tabId: 3, connected: true, snapshot: shadowSnap, nowMs: now))
    }

    func testSnapshotScopedToProjectKey() {
        let projA = ChiefProjectIntegration(
            projectKey: "github.com/im/platform", repoPath: "/tmp/platform", repoName: "platform",
            status: .green,
            mergedBranches: [ChiefMergedBranch(branch: "chief/hearts", goalId: "g1", title: "Concept hearts")],
            overlapWarnings: [
                ChiefFileOverlap(file: "src/concepts.ts", threads: [
                    ChiefOverlapThread(id: "t1", title: "Hearts", branch: "chief/hearts", runtime: .claude),
                    ChiefOverlapThread(id: "t2", title: "Comments", branch: "chief/comments", runtime: .agy),
                ])
            ],
            activeThreadCount: 2, openDecisionCount: 1
        )
        let t1 = ChiefThread(id: "t1", runtime: .claude, host: "knife-tab", nativeId: "s1", projectKey: "github.com/im/platform", title: "Hearts", state: .working)
        let t2 = ChiefThread(id: "t2", runtime: .agy, host: "knife-tab", nativeId: "a1", projectKey: "github.com/im/other", title: "Other", state: .working)
        let d1 = ChiefDecision(id: "d1", threadId: "t1", kind: .hardStop, title: "stop", detail: "deploy")
        let d2 = ChiefDecision(id: "d2", threadId: "t2", kind: .productCall, title: "other", detail: "x")

        let snap = ChiefSnapshot(projects: [projA], threads: [t1, t2], decisions: [d1, d2])
        let scoped = snap.scoped(to: "github.com/im/platform")
        XCTAssertEqual(scoped.project?.repoName, "platform")
        XCTAssertEqual(scoped.threads.map(\.id), ["t1"])
        XCTAssertEqual(scoped.decisions.map(\.id), ["d1"])
    }

    func testJobsModeDecodesAndLeavesHisTabsAlone() throws {
        func mode(_ raw: String) throws -> ChiefMode { try JSONDecoder().decode([ChiefMode].self, from: Data("[\"\(raw)\"]".utf8))[0] }
        XCTAssertEqual(try mode("jobs"), .jobs)
        XCTAssertEqual(try mode("something newer"), .shadow)
        var his = ChiefThread(id: "a", runtime: .claude, host: "knife-tab", nativeId: "s", knifeTabId: 1, title: "his", state: .idle)
        let snap = { (t: ChiefThread) in ChiefSnapshot(mode: .jobs, threads: [t]) }
        XCTAssertFalse(ChiefFreeze.shouldSuppressAutoAnswer(tabId: 1, connected: true, snapshot: snap(his), nowMs: 1_000_000))
        his.goalId = "goal_1"
        XCTAssertTrue(ChiefFreeze.shouldSuppressAutoAnswer(tabId: 1, connected: true, snapshot: snap(his), nowMs: 1_000_000))
    }
}
