import KnifeKit
import XCTest
@testable import Chief

final class StatusTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func state(_ s: TalkThreadState, age: TimeInterval = 0, lease: TimeInterval? = nil, machine: String? = nil, claimed: String? = nil,
                       chief: [(TalkMessageKind, TimeInterval)] = []) -> (SavedState, TalkThread) {
        var st = SavedState()
        let t = TalkThread(id: "t", title: "T", state: s, machine: machine, leaseUntil: lease.map { now + $0 }, createdAt: now - age, updatedAt: now - (chief.last?.1 ?? age))
        st.threads["t"] = t
        st.messages["m"] = TalkMessage(id: "m", threadId: "t", role: .you, kind: .request, text: "x", createdAt: now - age, claimedBy: claimed)
        for (i, c) in chief.enumerated() { st.messages["c\(i)"] = TalkMessage(id: "c\(i)", threadId: "t", role: .chief, kind: c.0, text: "y", createdAt: now - c.1) }
        st.machines["book"] = TalkMachine(id: "book", displayName: "MacBook", role: .primary, lastSeen: now, projects: [])
        st.machines["mini"] = TalkMachine(id: "mini", displayName: "HQ mini", role: .backup, lastSeen: now, projects: [])
        return (st, t)
    }
    private func of(_ s: (SavedState, TalkThread), _ p: TalkStatus.Phone = .init()) -> TalkStatus { .of(s.1, in: s.0, phone: p, now: now) }

    func testSentThenNobody() {
        XCTAssertEqual(of(state(.sent, age: 89)), .sent)
        XCTAssertEqual(of(state(.sent, age: 90)), .nobody(mac: nil))
        XCTAssertEqual(TalkStatus.nobody(mac: nil).full, "No Mac has picked this up yet. It starts when one is awake and Knife is taking phone requests.")
    }

    func testWorkingAndAsleep() {
        XCTAssertEqual(of(state(.working, age: 60, lease: 200, machine: "mini", claimed: "mini", chief: [(.started, 30)])).full, "Working on HQ mini")
        let asleep = of(state(.working, age: 900, lease: -1, machine: "book", claimed: "book", chief: [(.progress, 400)]))
        XCTAssertEqual(asleep, .asleep(mac: "MacBook"))
        XCTAssertEqual(asleep.full, "MacBook went to sleep. It will carry on when it wakes.")
        // picked up, before the Mac has written anything else
        XCTAssertEqual(of(state(.sent, age: 20, machine: nil, claimed: "book")), .working(mac: "MacBook"))
        // a Mac that has not introduced itself
        XCTAssertEqual(of(state(.working, age: 60, lease: 200, machine: "other", claimed: "other", chief: [(.started, 30)])).full, "Working on your Mac")
    }

    func testEnds() {
        XCTAssertEqual(of(state(.done, age: 900, machine: "book", claimed: "book", chief: [(.result, 10)])), .done)
        XCTAssertEqual(of(state(.failed, age: 900, machine: "book", claimed: "book", chief: [(.result, 10)])), .failed)
        XCTAssertEqual(of(state(.waiting, age: 900, machine: "mini", claimed: "mini")), .waiting(mac: "MacBook"))
    }

    func testAFollowUpOutranksTheOldState() {
        var s = state(.done, age: 900, machine: "book", claimed: "book", chief: [(.result, 300)])
        s.0.messages["n"] = TalkMessage(id: "n", threadId: "t", role: .you, kind: .request, text: "and this", createdAt: now - 5)
        XCTAssertEqual(of(s), .sent)
        s.0.messages["n"]?.createdAt = now - 200
        XCTAssertEqual(of(s), .nobody(mac: "MacBook"))
        s.0.messages["n"]?.claimedBy = "book"
        XCTAssertEqual(of(s), .working(mac: "MacBook"))
    }

    func testStillOnThePhone() {
        var s = state(.sent, age: 300)
        s.0.outbox = [OutboxItem(id: "m", work: .message(newThread: true), holdUntil: now + 3)]
        XCTAssertEqual(of(s), .holding)
        s.0.outbox[0].holdUntil = nil
        XCTAssertEqual(of(s), .sending)
        XCTAssertEqual(of(s, .init(online: false)), .offline)
        XCTAssertEqual(of(s, .init(trouble: true)), .trouble)
        XCTAssertEqual(of(s, .init(online: false, signedIn: false)), .signedOut)
    }

    func testStopAndSwitch() {
        var s = state(.working, age: 900, lease: 200, machine: "book", claimed: "book", chief: [(.progress, 30)])
        s.0.messages["s"] = TalkMessage(id: "s", threadId: "t", role: .you, kind: .command, text: "", payload: { var p = TalkPayload(); p.command = "stop"; return p }(), createdAt: now - 1)
        XCTAssertEqual(of(s), .stopping)
        s.1.state = .stopped; s.1.updatedAt = now
        XCTAssertEqual(of(s), .stopped)
        s.1.state = .working
        s.0.messages["s"]?.payload.command = "retarget"
        XCTAssertEqual(of(s), .switching)
    }

    func testAnOpenQuestionNeedsHimUntilItIsAnswered() {
        var s = waiting(asked("q", kind: .question, at: now - 20), now: now)
        XCTAssertEqual(TalkStatus.of(s.threads["t"]!, in: s, now: now), .question)
        s.messages["z"] = TalkMessage(id: "z", threadId: "t", role: .you, kind: .answer, text: "One", replyTo: "q", createdAt: now)
        XCTAssertEqual(TalkStatus.of(s.threads["t"]!, in: s, now: now), .sent)
        s.messages["z"] = nil
        s.threads["t"]?.state = .stopped; s.threads["t"]?.updatedAt = now
        XCTAssertEqual(TalkStatus.of(s.threads["t"]!, in: s, now: now), .stopped)
    }

    func testTranscriptCollapsesProgress() {
        let s = state(.working, age: 900, lease: 200, machine: "book", claimed: "book", chief: [(.started, 500), (.progress, 400), (.progress, 30)])
        let items = Transcript.items(s.0.messages(in: "t"), thread: s.1, status: of(s))
        XCTAssertEqual(items.map(\.id), ["m", "live"])
        let quiet = Transcript.items(s.0.messages(in: "t"), thread: s.1, status: .asleep(mac: "MacBook"))
        XCTAssertEqual(quiet.map(\.id), ["m"])
    }

    func testVocabularyAndProjects() {
        let p = TalkProject(name: "tennis-ios", path: "/a", remote: "r", branch: nil, head: nil, dirty: 0, unpushed: 0, checkedAt: now)
        var onMini = p; onMini.path = "/b"
        let macs = [TalkMachine(id: "mini", displayName: "HQ mini", role: .backup, lastSeen: now, projects: [onMini]),
                    TalkMachine(id: "book", displayName: "MacBook", role: .primary, lastSeen: now, projects: [p])]
        let v = Words.vocabulary(macs)
        XCTAssertTrue(v.contains("Olto") && v.contains("tennis ios") && v.contains("tennis-ios"))
        XCTAssertEqual(v.count, Set(v).count)
        XCTAssertEqual(Words.projects(macs, for: TalkThread(title: "x")).map(\.path), ["/a"])
        XCTAssertEqual(Words.projects(macs, for: TalkThread(title: "x", machine: "mini")).map(\.path), ["/b"])
        XCTAssertEqual(Words.heading(TalkThread(title: "x", projectName: "tennis-ios", runtime: "agy")), "tennis-ios · Antigravity")
        XCTAssertNil(Words.heading(TalkThread(title: "x")))
    }

    func testTitle() {
        XCTAssertEqual(SavedState.title(from: "Fix  the\ncrash"), "Fix the crash")
        let long = SavedState.title(from: String(repeating: "word ", count: 40))
        XCTAssertTrue(long.hasSuffix("word…") && long.count <= 61)
    }
}
