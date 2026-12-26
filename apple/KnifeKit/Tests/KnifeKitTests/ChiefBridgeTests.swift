#if os(macOS)
import XCTest
@testable import KnifeKit

/// A phone, a MacBook (primary) and a mini (backup) on one zone in memory, each Mac with its own Chief.
final class ChiefBridgeTests: XCTestCase {
    final class Clock: @unchecked Sendable { var t = Date(timeIntervalSince1970: 1_800_000_000) }
    final class Flag: @unchecked Sendable { var on = true }
    final class Git: ChiefGitWork, @unchecked Sendable {
        var refresh = ChiefGit.Refresh.ready(path: "/mini/tennis"), copy: String? = "/copy/tennis"
        var refreshed = 0, copied = 0
        func refresh(_ local: ChiefLocalProject?, to view: TalkProject) async -> ChiefGit.Refresh { refreshed += 1; return refresh }
        func fromGitHub(_ local: ChiefLocalProject?, name: String, remote: String, branch: String?) async -> String? { copied += 1; return copy }
    }
    final class Mac: @unchecked Sendable {
        let name: String, role: TalkMachineRole, clock: Clock
        let cloud: FakeChiefCloud, chief = FakeChief(), git = Git(), store = ChiefBridgeMemory(), awake = Flag()
        var engine: ChiefBridgeEngine!
        init(_ name: String, _ role: TalkMachineRole, _ clock: Clock, _ cloud: FakeChiefCloud) {
            self.name = name; self.role = role; self.clock = clock; self.cloud = cloud
            launch()
        }
        /// A new process: only `store`, the change token and Chief are what they were.
        func launch(role: TalkMachineRole? = nil) {
            let clock = clock, awake = awake
            engine = ChiefBridgeEngine(me: .init(machine: name, displayName: name == "mbp" ? "MacBook" : "HQ mini", role: role ?? self.role),
                                       cloud: cloud, chief: chief, git: git, store: store,
                                       projects: { [.init(name: "tennis", path: "/mini/tennis", remote: "https://github.com/e/tennis.git")] },
                                       awake: { awake.on }, now: { clock.t })
        }
        @discardableResult func tick() async -> ChiefBridgeStatus { await engine.tick(fetch: true) }
        var submitted: [String] { chief.calls("job.submit").compactMap { $0["requestId"] as? String } }
    }

    let clock = Clock()
    var phone: FakeChiefCloud!, mbp: Mac!, mini: Mac!

    override func setUp() async throws {
        phone = FakeChiefCloud(zone: FakeZone(), role: "ios")
        mbp = Mac("mbp", .primary, clock, phone.peer(role: "mac")); mini = Mac("mini", .backup, clock, phone.peer(role: "mac"))
    }

    func pass(_ seconds: TimeInterval) { clock.t += seconds }
    @discardableResult
    func ask(_ text: String = "fix the serve", _ thread: String = "t1", id: String = "r1") async throws -> TalkMessage {
        if try await self.thread(thread) == nil { try await phone.save(thread: TalkThread(id: thread, title: text, lastLine: text, createdAt: clock.t, updatedAt: clock.t)) }
        let m = TalkMessage(id: id, threadId: thread, role: .you, kind: .request, text: text, createdAt: clock.t)
        try await phone.save(message: m)
        return m
    }
    func reply(to q: TalkMessage, choice: String? = nil, text: String = "", approved: Bool? = nil, exact: String? = nil, id: String? = nil) async throws {
        var p = TalkPayload(); p.choice = choice; p.approved = approved; p.exact = exact
        try await phone.save(message: TalkMessage(id: id ?? q.id + ".answer", threadId: q.threadId, role: .you, kind: .answer, text: choice ?? text, payload: p, replyTo: q.id, createdAt: clock.t))
    }
    func command(_ c: String, _ thread: String = "t1", path: String? = nil) async throws {
        var p = TalkPayload(); p.command = c; p.projectPath = path
        try await phone.save(message: TalkMessage(id: "cmd-\(c)", threadId: thread, role: .you, kind: .command, text: c, payload: p, createdAt: clock.t))
    }
    func thread(_ id: String = "t1") async throws -> TalkThread? { try await phone.everything().threads.first { $0.id == id } }
    func messages(_ kind: TalkMessageKind? = nil, _ id: String = "t1") async throws -> [TalkMessage] {
        try await phone.everything().messages.filter { $0.threadId == id && (kind == nil || $0.kind == kind) }.sorted { $0.createdAt < $1.createdAt }
    }
    /// What the MacBook last said about tennis.
    func report(dirty: Int = 0, unpushed: Int = 0, remote: String? = "git@github.com:e/tennis.git") async throws {
        _ = try await mbp.engine.publish(projects: [TalkProject(name: "tennis", path: "/mbp/tennis", remote: remote, branch: "main", head: "abc", dirty: dirty, unpushed: unpushed, checkedAt: clock.t)])
        mini.chief.preview = ["kind": "code", "projectPath": "/mini/tennis", "projectName": "tennis", "runtime": "claude"]
    }

    // ─── The ordinary day ───

    func testARequestFromPhoneToResult() async throws {
        try await ask()
        await mini.tick()
        let s = await mbp.tick()
        XCTAssertEqual(s, .working(1)); XCTAssertEqual(mbp.submitted, ["r1"])
        var t = try await thread()
        XCTAssertEqual(t?.state, .working); XCTAssertEqual(t?.machine, "mbp"); XCTAssertEqual(t?.leaseUntil, clock.t + 300)
        mbp.chief.emit("started", "t1", at: clock.t, ["projectName": "tennis", "projectPath": "/mbp/tennis", "runtime": "claude", "kind": "code", "title": "Fix the serve"])
        mbp.chief.emit("progress", "t1", at: clock.t, ["text": "Reading the coach screen"])
        pass(5); await mbp.tick()
        var awake = await mbp.engine.keepsAwake; XCTAssertTrue(awake)
        mbp.chief.emit("result", "t1", at: clock.t, ["text": "The serve works again.", "ok": true, "links": [["title": "PR", "url": "https://x"]]])
        pass(5); await mbp.tick(); pass(100); await mini.tick()
        t = try await thread()
        XCTAssertEqual(t?.state, .done); XCTAssertEqual(t?.title, "Fix the serve"); XCTAssertEqual(t?.lastLine, "The serve works again."); XCTAssertNil(t?.leaseUntil)
        let kinds = try await messages().map(\.kind)
        XCTAssertEqual(kinds, [.request, .started, .progress, .result])
        XCTAssertEqual(phone.pushes.map(\.kind), ["done"], "nothing for progress")
        XCTAssertTrue(mini.submitted.isEmpty)
        awake = await mbp.engine.keepsAwake; XCTAssertFalse(awake)
    }

    func testOffTouchesNothing() async throws {
        mbp.launch(role: .off)
        let before = phone.zone.calls.count, s = await mbp.tick()
        XCTAssertEqual(s, .off); XCTAssertEqual(phone.zone.calls.count, before); XCTAssertTrue(mbp.chief.calls("job.events").isEmpty)
        let sent = try await mbp.engine.publish(projects: []); XCTAssertFalse(sent)
        await mbp.engine.willSleep(); XCTAssertEqual(phone.zone.calls.count, before)
    }

    func testNotSignedIn() async throws {
        phone.zone.account = false
        let s = await mbp.tick(); XCTAssertEqual(s, .notSignedIn)
    }

    // ─── Which Mac ───

    func testTwoMacsRacing() async throws {
        for i in 0..<30 {
            try await ask("do \(i)", "t\(i)", id: "r\(i)")
        }
        await mini.tick() // seen; from here on both may take them
        pass(100)
        async let a = mbp.tick(); async let b = mini.tick(); _ = await (a, b)
        await mbp.tick(); await mini.tick()
        XCTAssertEqual((mbp.submitted + mini.submitted).sorted(), (0..<30).map { "r\($0)" }.sorted(), "each exactly once")
    }

    func testBackupWaitsAMinute() async throws {
        try await ask("what's on today")
        await mini.tick(); pass(59); await mini.tick()
        XCTAssertTrue(mini.submitted.isEmpty)
        pass(1); await mini.tick()
        XCTAssertEqual(mini.submitted, ["r1"])
        let t = try await thread(); XCTAssertEqual(t?.machine, "mini")
    }

    /// Said on a plane, sent on landing: old when it arrives, but an awake MacBook still gets it.
    func testAnOldRequestStillGoesToTheMacBookFirst() async throws {
        let m = TalkMessage(id: "r1", threadId: "t1", role: .you, kind: .request, text: "x", createdAt: clock.t - 3600)
        try await phone.save(message: m)
        await mini.tick(); XCTAssertTrue(mini.submitted.isEmpty)
        await mbp.tick(); XCTAssertEqual(mbp.submitted, ["r1"])
    }

    func testChiefNotRunningOrTooOldLeavesItForTheBackup() async throws {
        try await ask("what's on today")
        mbp.chief.running = false
        var s = await mbp.tick(); XCTAssertEqual(s, .chiefNotRunning)
        mbp.chief.running = true; mbp.chief.knowsJobs = false
        s = await mbp.tick(); XCTAssertEqual(s, .chiefTooOld)
        let m = try await messages(.request); XCTAssertNil(m[0].claimedBy)
        await mini.tick(); pass(61); await mini.tick()
        XCTAssertEqual(mini.submitted, ["r1"])
    }

    func testADarkWakeClaimsNothing() async throws {
        mbp.awake.on = false
        try await ask()
        await mbp.tick()
        let m = try await messages(.request); XCTAssertNil(m[0].claimedBy); XCTAssertTrue(mbp.submitted.isEmpty)
        mbp.awake.on = true; await mbp.tick(); XCTAssertEqual(mbp.submitted, ["r1"])
    }

    func testAClaimChiefNeverTookIsGivenBack() async throws {
        try await ask("what's on today")
        mbp.chief.failing["job.submit"] = .notRunning(61)
        await mbp.tick()
        var m = try await messages(.request); XCTAssertEqual(m[0].claimedBy, "mbp", "a moment's grace")
        pass(25); await mbp.tick()
        m = try await messages(.request); XCTAssertNil(m[0].claimedBy)
        await mini.tick(); pass(61); await mini.tick()
        XCTAssertEqual(mini.submitted, ["r1"])
    }

    func testARefusalIsGivenBackAtOnceAndShown() async throws {
        try await ask()
        mbp.chief.failing["job.submit"] = .refused("watching only")
        let s = await mbp.tick()
        XCTAssertEqual(s, .trouble("Chief: watching only"))
        let m = try await messages(.request); XCTAssertNil(m[0].claimedBy)
        pass(20); await mbp.tick(); XCTAssertEqual(mbp.submitted.count, 1, "not again right away")
        mbp.chief.failing = [:]; pass(300)
        let ok = await mbp.tick(); XCTAssertEqual(ok, .working(1))
    }

    /// No reply isn't a no: Chief may be running it. Given back too soon, both Macs would.
    func testNoReplyIsHeldLonger() async throws {
        try await ask()
        mbp.chief.failing["job.submit"] = .noReply
        await mbp.tick(); pass(60); await mbp.tick()
        var m = try await messages(.request); XCTAssertEqual(m[0].claimedBy, "mbp")
        await mbp.engine.willSleep()
        m = try await messages(.request); XCTAssertEqual(m[0].claimedBy, "mbp")
        pass(61); await mbp.tick()
        m = try await messages(.request); XCTAssertNil(m[0].claimedBy)
    }

    // ─── Dying at the worst moment ───

    func testCrashBetweenClaimAndSubmit() async throws {
        try await ask()
        mbp.chief.failing["job.submit"] = .notRunning(61) // claimed, and then the app is gone
        await mbp.tick()
        mbp.chief.failing = [:]
        mbp.launch()
        await mbp.tick()
        XCTAssertEqual(mbp.submitted.count, 2); XCTAssertEqual(Set(mbp.submitted), ["r1"])
        let t = try await thread(); XCTAssertEqual(t?.state, .working)
        await mini.tick(); pass(300); await mini.tick(); XCTAssertTrue(mini.submitted.isEmpty)
    }

    /// The same, with the bridge's own file gone as well: the claim in iCloud is all there is.
    func testCrashAfterClaimWithNothingStored() async throws {
        let m = try await ask()
        _ = try await mbp.cloud.claim(message: m, machine: "mbp")
        await mbp.tick()
        XCTAssertEqual(mbp.submitted, ["r1"])
    }

    func testCrashAfterSubmitDoesNotReopenFinishedWork() async throws {
        try await ask()
        await mini.tick()
        await mbp.engine.tick(fetch: true)
        mbp.chief.emit("result", "t1", at: clock.t, ["text": "Done.", "ok": true])
        pass(5); await mbp.tick()
        // an older copy of the file: it doesn't know the request was handed over, nor the result
        mbp.store.broken = true; mbp.launch(); mbp.store.broken = false
        let fresh = Mac("mbp", .primary, clock, mbp.cloud); fresh.cloud.forgetToken()
        fresh.engine = ChiefBridgeEngine(me: .init(machine: "mbp", displayName: "MacBook", role: .primary), cloud: fresh.cloud, chief: mbp.chief, git: fresh.git,
                                         store: ChiefBridgeMemory(), projects: { [] }, awake: { true }, now: { [clock] in clock.t })
        await fresh.engine.tick(fetch: true)
        let t = try await thread(); XCTAssertEqual(t?.state, .done)
        XCTAssertEqual(mbp.submitted, ["r1", "r1"], "asked again, and Chief knows it")
        XCTAssertEqual(phone.pushes.count, 1); let n = try await messages(.result).count; XCTAssertEqual(n, 1)
    }

    func testCrashBetweenEventAndICloud() async throws {
        try await ask(); await mbp.tick()
        mbp.chief.emit("question", "t1", at: clock.t, ["messageId": "q1", "text": "Which court?", "choices": ["A", "B"]])
        for op in 1...3 { // the message, then the thread, then the alert doesn't make it
            pass(10); await mbp.engine.tick(); phone.zone.fail("save", .offline)
            if op > 1 { mbp.launch() }
            await mbp.tick()
        }
        phone.zone.fail("save", .offline); await mbp.tick(); mbp.launch(); await mbp.tick()
        let q = try await messages(.question)
        XCTAssertEqual(q.count, 1); XCTAssertEqual(q[0].payload.choices, ["A", "B"])
        let t = try await thread(); XCTAssertEqual(t?.state, .needsYou); XCTAssertEqual(phone.pushes.count, 1)
    }

    func testEachWriteOfAnEventCanFail() async throws {
        for failing in 0..<3 {
            try await setUp()
            try await ask(); await mbp.tick()
            mbp.chief.emit("question", "t1", at: clock.t, ["messageId": "q1", "text": "Which court?", "choices": ["A"]])
            let count = Counter()
            phone.zone.beforeSave = { [zone = phone.zone] _ in if count.next() == failing { zone.fail("save", .offline) } }
            pass(10); await mbp.tick()
            phone.zone.beforeSave = nil
            mbp.launch(); pass(10); await mbp.tick()
            let n = try await messages(.question).count, t = try await thread()
            XCTAssertEqual(n, 1); XCTAssertEqual(t?.state, .needsYou); XCTAssertEqual(phone.pushes.count, 1, "write \(failing)")
        }
    }
    final class Counter: @unchecked Sendable { private var n = -1; private let l = NSLock(); func next() -> Int { l.lock(); defer { l.unlock() }; n += 1; return n } }

    /// iCloud took everything, but the app died before it could note the seq: all of it again, and nothing doubles.
    func testReplayedEvents() async throws {
        try await ask(); await mbp.tick()
        mbp.chief.emit("started", "t1", at: clock.t, ["projectName": "tennis", "title": "Serve"])
        mbp.chief.emit("question", "t1", at: clock.t + 1, ["messageId": "q1", "text": "Which?", "choices": []])
        mbp.chief.emit("result", "t1", at: clock.t + 2, ["text": "Done.", "ok": false])
        for _ in 0..<3 { mbp.store.broken = true; pass(10); await mbp.tick(); mbp.store.broken = false; mbp.launch() }
        pass(10); await mbp.tick()
        let kinds = try await messages().map(\.kind), t = try await thread()
        XCTAssertEqual(kinds, [.request, .started, .question, .result]); XCTAssertEqual(t?.state, .failed)
        XCTAssertEqual(phone.pushes.map(\.kind), ["needs_you", "failed"])
    }

    func testAnEventICloudWillNeverTake() async throws {
        try await ask(); await mbp.tick()
        mbp.chief.emit("approval", "t1", at: clock.t, ["messageId": "a1", "title": "Send", "exact": String(repeating: "x", count: 1_200_000), "actionKind": "send"])
        mbp.chief.emit("progress", "t1", at: clock.t + 1, ["text": "going on"])
        pass(5); await mbp.tick()
        let all = try await messages()
        XCTAssertEqual(all.map(\.kind), [.request, .notice, .progress]); XCTAssertEqual(phone.pushes.count, 1)
    }

    func testTokenExpiry() async throws {
        try await ask(); await mbp.tick()
        phone.zone.expireTokens(); pass(20)
        await mbp.tick()
        XCTAssertEqual(mbp.submitted, ["r1"], "everything came again, nothing ran again")
        try await ask("and the volley", id: "r2"); await mbp.tick()
        XCTAssertEqual(mbp.submitted, ["r1", "r2"])
    }

    // ─── Questions, approvals, commands ───

    func testAnswerGoesToTheMacThatAsked() async throws {
        try await ask(); await mbp.tick()
        mbp.chief.emit("question", "t1", at: clock.t, ["messageId": "q.1", "text": "Which?", "choices": ["A"]])
        pass(5); await mbp.tick(); await mini.tick()
        let q = try await messages(.question)[0]
        try await reply(to: q, choice: "A")
        await mini.tick(); pass(200); await mini.tick()
        XCTAssertTrue(mini.chief.calls("job.answer").isEmpty)
        await mbp.tick()
        let a = mbp.chief.calls("job.answer")
        XCTAssertEqual(a.count, 1); XCTAssertEqual(a[0]["messageId"] as? String, "q.1"); XCTAssertEqual(a[0]["choice"] as? String, "A"); XCTAssertNil(a[0]["approved"])
        let t = try await thread(); XCTAssertEqual(t?.state, .working)
    }

    func testApprovalCoversTheExactTextOnly() async throws {
        for (exact, expected) in [("Dear Joe", true), ("Dear Jo", false)] as [(String, Bool)] {
            try await setUp()
            try await ask(); await mbp.tick()
            mbp.chief.emit("approval", "t1", at: clock.t, ["messageId": "a1", "title": "Email Joe about Dear Joe", "exact": "Dear Joe", "actionKind": "send"])
            pass(5); await mbp.tick()
            let q = try await messages(.approval)[0]
            XCTAssertEqual(q.payload.exact, "Dear Joe")
            XCTAssertFalse(phone.pushes[0].text.contains("Joe"), "the lock screen says only that one is needed")
            try await reply(to: q, text: "Send", approved: true, exact: exact); pass(5); await mbp.tick()
            XCTAssertEqual(mbp.chief.calls("job.answer").first?["approved"] as? Bool, expected)
        }
    }

    func testStop() async throws {
        try await ask(); await mbp.tick()
        try await command("stop"); pass(5); await mbp.tick()
        XCTAssertEqual(mbp.chief.calls("job.stop").count, 1)
    }

    func testStopBeforeItStarted() async throws {
        try await ask("what's on today"); pass(5); try await command("stop")
        await mini.tick(); pass(61); await mini.tick()
        XCTAssertTrue(mini.submitted.isEmpty)
        let t = try await thread(); XCTAssertEqual(t?.state, .stopped)
        await mbp.tick(); XCTAssertTrue(mbp.submitted.isEmpty)
    }

    func testADeletedThreadIsStoppedAndStaysGone() async throws {
        try await ask(); await mbp.tick()
        try await phone.delete(threadId: "t1")
        mbp.chief.emit("result", "t1", at: clock.t, ["text": "Done."])
        pass(5); await mbp.tick(); pass(15); await mbp.tick()
        XCTAssertEqual(mbp.chief.calls("job.stop").count, 1)
        XCTAssertTrue(phone.zone.names("thread-").isEmpty); XCTAssertTrue(phone.zone.names("msg-").isEmpty); XCTAssertTrue(phone.pushes.isEmpty)
    }

    func testLeaseIsRenewedWhileChiefIsThere() async throws {
        try await ask(); await mbp.tick(); let start = clock.t
        pass(30); await mbp.tick()
        var t = try await thread(); XCTAssertEqual(t?.leaseUntil, start + 300)
        pass(31); await mbp.tick()
        t = try await thread(); XCTAssertEqual(t?.leaseUntil, start + 361)
        mbp.awake.on = false; pass(400); await mbp.tick() // a dark wake doesn't claim to be working
        t = try await thread(); XCTAssertEqual(t?.isStalled(now: clock.t), true)
    }

    // ─── The backup ───

    func testCleanAndPushedRunsOnTheMini() async throws {
        try await report(); try await ask(); await mini.tick(); pass(61); await mini.tick()
        XCTAssertEqual(mini.git.refreshed, 1)
        XCTAssertEqual(mini.chief.calls("job.submit").first?["projectPath"] as? String, "/mini/tennis")
    }

    func testUnsafeAsksOnceThenWaits() async throws {
        try await report(unpushed: 2); try await ask(); await mini.tick(); pass(61); await mini.tick(); pass(30); await mini.tick()
        XCTAssertTrue(mini.submitted.isEmpty); XCTAssertEqual(phone.pushes.count, 1)
        let q = try await messages(.question)
        XCTAssertEqual(q.map(\.text), ["Your MacBook has newer work on tennis that isn’t on GitHub."])
        XCTAssertEqual(q[0].payload.choices, [ChiefTalk.waitForPrimary, ChiefTalk.useGitHubVersion])
        var t = try await thread(); XCTAssertEqual(t?.state, .needsYou); XCTAssertEqual(t?.machine, "mini")

        try await reply(to: q[0], choice: ChiefTalk.waitForPrimary); pass(5); await mini.tick(); pass(500); await mini.tick()
        t = try await thread(); XCTAssertEqual(t?.state, .waiting); XCTAssertNil(t?.machine)
        XCTAssertTrue(mini.submitted.isEmpty)
        await mbp.tick()
        XCTAssertEqual(mbp.submitted, ["r1"])
        t = try await thread(); XCTAssertEqual(t?.state, .working); XCTAssertEqual(t?.machine, "mbp")
        await mini.tick(); pass(100); await mini.tick(); XCTAssertTrue(mini.submitted.isEmpty)
    }

    func testUseTheGitHubVersion() async throws {
        try await report(dirty: 1); try await ask(); await mini.tick(); pass(61); await mini.tick()
        mini.launch() // the question survives a relaunch
        mini.git.copy = nil
        try await reply(to: try await messages(.question)[0], choice: ChiefTalk.useGitHubVersion); pass(5); await mini.tick()
        XCTAssertTrue(mini.submitted.isEmpty)
        let q = try await messages(.question); XCTAssertEqual(q.count, 2, "it couldn't be fetched: asked again")
        mini.git.copy = "/copy/tennis"
        try await reply(to: q[1], choice: ChiefTalk.useGitHubVersion); pass(5); await mini.tick()
        XCTAssertEqual(mini.chief.calls("job.submit").first?["projectPath"] as? String, "/copy/tennis")
        let t = try await thread(); XCTAssertEqual(t?.state, .working); XCTAssertEqual(t?.machine, "mini")
        await mbp.tick(); XCTAssertTrue(mbp.submitted.isEmpty)
    }

    func testNoGitHubCopyOffersOnlyWaiting() async throws {
        try await report(remote: nil)
        mini.launch()
        try await ask(); await mini.tick(); pass(61); await mini.tick()
        let q = try await messages(.question); XCTAssertEqual(q[0].payload.choices, [ChiefTalk.waitForPrimary])
    }

    func testTheMinisOwnChangesAreAskedAbout() async throws {
        try await report(); mini.git.refresh = .ownChanges
        try await ask(); await mini.tick(); pass(61); await mini.tick()
        XCTAssertTrue(mini.submitted.isEmpty)
        let q = try await messages(.question); XCTAssertEqual(q[0].text, "The copy of tennis on the HQ mini has changes of its own, so I haven’t started.")
    }

    func testAProjectTheMacBookNeverReported() async throws {
        mini.chief.preview = ["kind": "code", "projectPath": "/mini/tennis", "projectName": "tennis"]
        try await ask(); await mini.tick(); pass(61); await mini.tick()
        XCTAssertTrue(mini.submitted.isEmpty); let q = try await messages(.question); XCTAssertEqual(q.count, 1)
    }

    /// The MacBook did the first part and went to sleep; "and also …" arrives.
    func testFollowUpToAThreadOfTheSleepingMac() async throws {
        try await report(); try await ask(); await mbp.tick(); await mini.tick()
        mbp.chief.emit("started", "t1", at: clock.t, ["projectName": "tennis", "projectPath": "/mbp/tennis", "runtime": "claude", "kind": "code", "title": "Serve"])
        mbp.chief.emit("result", "t1", at: clock.t + 1, ["text": "The serve works.", "ok": true])
        pass(5); await mbp.tick(); pass(600)
        try await ask("and the volley", id: "r2")
        await mini.tick(); pass(59); await mini.tick(); XCTAssertTrue(mini.submitted.isEmpty)
        pass(2); await mini.tick()
        let s = mini.chief.calls("job.submit")
        XCTAssertEqual(s.first?["requestId"] as? String, "r2"); XCTAssertEqual(s.first?["projectPath"] as? String, "/mini/tennis")
        XCTAssertEqual((s.first?["context"] as? [[String: String]])?.map { $0["text"] }, ["fix the serve", "The serve works."])
        let t = try await thread(); XCTAssertEqual(t?.machine, "mini")
    }

    func testFollowUpWhileTheSleepingMacIsInTheMiddleOfIt() async throws {
        try await report(); try await ask(); await mbp.tick()
        pass(600); try await ask("and the volley", id: "r2")
        await mini.tick(); pass(61); await mini.tick()
        XCTAssertTrue(mini.submitted.isEmpty, "clean on GitHub or not, the work is in the MacBook's worktree")
        try await reply(to: try await messages(.question)[0], choice: ChiefTalk.waitForPrimary); pass(5); await mini.tick()
        let t = try await thread(); XCTAssertEqual(t?.machine, "mbp"); XCTAssertEqual(t?.state, .waiting)
        await mbp.tick(); XCTAssertEqual(mbp.submitted, ["r1", "r2"])
    }

    /// The thread went on on the mini. What the MacBook still has to say is shown, and changes nothing else.
    func testLateNewsFromTheOtherMac() async throws {
        try await ask("what's on today"); await mbp.tick(); pass(600)
        try await ask("never mind, what's on tomorrow", id: "r2"); await mini.tick(); pass(61); await mini.tick()
        mbp.chief.emit("question", "t1", at: clock.t, ["messageId": "q1", "text": "Which calendar?", "choices": []])
        await mbp.tick()
        let t = try await thread(); XCTAssertEqual(t?.machine, "mini"); XCTAssertEqual(t?.state, .working)
        let q = try await messages(.question)[0]
        try await reply(to: q, text: "work"); await mini.tick(); await mbp.tick()
        XCTAssertTrue(mini.chief.calls("job.answer").isEmpty); XCTAssertEqual(mbp.chief.calls("job.answer").count, 1)
    }

    // ─── Publishing ───

    func testPublishesOnlyNews() async throws {
        func p(_ dirty: Int) -> [TalkProject] { [TalkProject(name: "a", path: "/a", remote: "r", branch: "main", head: "x", dirty: dirty, unpushed: 0, checkedAt: clock.t)] }
        var sent = try await mbp.engine.publish(projects: p(0)); XCTAssertTrue(sent)
        pass(600); sent = try await mbp.engine.publish(projects: p(0)); XCTAssertFalse(sent, "only the time is new")
        sent = try await mbp.engine.publish(projects: p(1)); XCTAssertTrue(sent)
        await mbp.tick() // who it is hasn't changed: the projects stay
        let m = try await phone.everything().machines; XCTAssertEqual(m.first?.projects.map(\.dirty), [1])
    }

    // ─── The socket ───

    func testSocket() async throws {
        let path = NSTemporaryDirectory() + "chief-\(UUID().uuidString.prefix(8)).sock"
        let socket = ChiefSocket(path: path), jobs = ChiefJobs(rpc: socket), server = FakeChief()
        do { _ = try await jobs.events(after: 0); XCTFail() } catch { guard case .notRunning? = error as? ChiefRPCError else { return XCTFail("\(error)") } }
        XCTAssertTrue(server.serve(at: path)); defer { server.hangUp(); unlink(path) }
        let first = try await jobs.submit(.init(requestId: "r", conversationId: "t", text: "quote \" and\nnewline ü"))
        let second = try await jobs.submit(.init(requestId: "r", conversationId: "t", text: "x"))
        XCTAssertFalse(first); XCTAssertTrue(second)
        XCTAssertEqual(server.calls("job.submit")[0]["text"] as? String, "quote \" and\nnewline ü"); XCTAssertNil(server.calls("job.submit")[0]["runtime"])
        for i in 0..<300 { server.emit("progress", "t", at: clock.t, ["text": String(repeating: "é", count: 500) + "\(i)"]) }
        let page = try await jobs.events(after: 0); XCTAssertEqual(page.events.count, 100); XCTAssertEqual(page.events[0].at, clock.t)
        server.failing["job.stop"] = .refused("no such job")
        do { _ = try await jobs.stop("t"); XCTFail() } catch { XCTAssertEqual(error as? ChiefRPCError, .refused("no such job")) }
        server.knowsJobs = false
        do { _ = try await jobs.events(after: 0); XCTFail() } catch { XCTAssertEqual(error as? ChiefRPCError, .tooOld) }
    }

    func testEventsDecodeLeniently() throws {
        let json = #"{"events":[{"seq":1,"conversationId":"t","type":"result","at":"2026-12-25T10:00:00.5Z","payload":{"text":"x","links":"nope","images":["/a"]}},{"seq":2,"type":"new"}],"last":2}"#
        let e = try JSONDecoder().decode(ChiefEvents.self, from: Data(json.utf8)).events
        XCTAssertEqual(e[0].payload.text, "x"); XCTAssertNil(e[0].payload.links); XCTAssertEqual(e[0].at.timeIntervalSince1970, 1_798_192_800.5, accuracy: 0.01)
        XCTAssertEqual(e[1].conversationId, "")
    }
}
#endif

#if os(macOS)
final class ChiefRehearsalTests: XCTestCase {
    func testRehearsal() async { let ok = await ChiefRehearsal.run { print($0) }; XCTAssertTrue(ok) }
}
#endif
