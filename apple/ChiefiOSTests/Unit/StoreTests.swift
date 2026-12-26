import KnifeKit
import XCTest
@testable import Chief

@MainActor
final class StoreTests: XCTestCase {
    private func threadId(_ s: ChiefStore) -> String { s.state.threads.values.first?.id ?? "" }

    // ─── Sending and undo ───

    func testSayingSomethingSendsItAfterTheUndoWindow() async {
        let rig = Rig()
        await rig.say()
        let id = threadId(rig.store)
        XCTAssertEqual(rig.store.status(rig.store.thread(id)!), .holding)
        XCTAssertEqual(rig.recordings.count, 1)
        await rig.store.flush()
        var saved = await rig.cloud.saved
        XCTAssertEqual(saved, [], "nothing leaves inside the undo window")
        rig.pass(5.1)
        await rig.store.flush()
        saved = await rig.cloud.saved
        let message = rig.store.state.messages.values.first!
        XCTAssertEqual(saved, ["thread \(id)", "message \(message.id)"])
        XCTAssertEqual(message.kind, .request)
        XCTAssertEqual(message.text, "fix the crash")
        XCTAssertTrue(rig.store.state.outbox.isEmpty)
        XCTAssertEqual(rig.recordings, [], "the recording goes once the words were sent")
    }

    func testUndoGivesTheWordsBack() async {
        let rig = Rig()
        await rig.say()
        rig.store.undo(threadId: threadId(rig.store))
        XCTAssertTrue(rig.store.state.threads.isEmpty && rig.store.state.messages.isEmpty && rig.store.state.outbox.isEmpty)
        XCTAssertEqual(rig.store.draft(.new)?.text, "fix the crash")
        XCTAssertEqual(rig.recordings.count, 1, "still kept with the words")
        rig.pass(60)
        await rig.store.flush()
        let saved = await rig.cloud.saved
        XCTAssertEqual(saved, [])
        rig.store.edit(.new, text: "fix the crash on the coach screen")
        rig.store.sendDraft(.new)
        rig.store.edit(.new, text: "") // what a text field does as it goes away
        XCTAssertNil(rig.store.draft(.new))
        XCTAssertEqual(rig.store.state.messages.values.map(\.text), ["fix the crash on the coach screen"])
        rig.store.undo(threadId: threadId(rig.store))
        rig.store.deleteDraft(.new)
        XCTAssertEqual(rig.recordings, [])
    }

    func testUndoIsTooLateOnceTheWindowCloses() async {
        let rig = Rig()
        await rig.say()
        rig.pass(5.1)
        rig.store.undo(threadId: threadId(rig.store))
        XCTAssertEqual(rig.store.state.outbox.count, 1)
        XCTAssertNil(rig.store.draft(.new))
    }

    func testAFollowUpGoesToItsThreadAndLeavesTheThreadRecordToTheMac() async {
        let rig = Rig(hold: 0)
        await rig.say()
        await rig.store.flush()
        let id = threadId(rig.store)
        await rig.say(.thread(id))
        await rig.store.flush()
        let threads = await rig.cloud.threads.count, messages = await rig.cloud.messages
        XCTAssertEqual(threads, 1)
        XCTAssertEqual(messages.map(\.threadId), [id, id])
    }

    // ─── The outbox ───

    func testSurvivesBeingKilledRightAfterSending() async {
        let first = Rig()
        await first.say()
        let again = Rig(folder: first.disk.folder) // the app starts again on the same files
        XCTAssertEqual(again.store.state.outbox.count, 1)
        again.pass(60)
        await again.store.flush()
        let messages = await again.cloud.messages
        XCTAssertEqual(messages.map(\.text), ["fix the crash"])
    }

    func testOfflineWaitsThenSendsInOrder() async {
        let rig = Rig(hold: 0)
        rig.store.setOnline(false)
        rig.capture.live = "one"; await rig.say()
        rig.pass(1)
        rig.capture.live = "two"; await rig.say()
        await rig.store.flush()
        var messages = await rig.cloud.messages
        XCTAssertEqual(messages.count, 0)
        XCTAssertTrue(rig.store.rows().allSatisfy { $0.status == .offline })
        rig.pass(600)
        rig.store.setOnline(true)
        await rig.store.flush()
        messages = await rig.cloud.messages
        XCTAssertEqual(messages.map(\.text), ["one", "two"])
        XCTAssertEqual(messages.map(\.createdAt), [rig.now.date, rig.now.date], "the backup's 60 s count from when it was really sent")
    }

    func testAFailedSaveIsKeptAndTriedAgainWithTheSameIds() async {
        let rig = Rig(hold: 0)
        await rig.cloud.setFailing(true)
        await rig.say()
        await rig.store.flush()
        XCTAssertEqual(rig.store.rows().first?.status, .trouble)
        XCTAssertEqual(rig.recordings.count, 1)
        let id = rig.store.state.outbox.first?.id
        await rig.cloud.setFailing(false)
        await rig.store.flush()
        let messages = await rig.cloud.messages
        XCTAssertEqual(messages.map(\.id), [id])
        XCTAssertFalse(rig.store.phone.trouble)
    }

    func testSignedOut() async {
        let rig = Rig(hold: 0)
        await rig.cloud.setAccount(false)
        await rig.say()
        await rig.store.flush()
        XCTAssertEqual(rig.store.rows().first?.status, .signedOut)
        await rig.cloud.setAccount(true)
        await rig.store.flush()
        XCTAssertEqual(rig.store.rows().first?.status, .sent)
    }

    func testPuttingThePhoneAwaySendsAtOnce() async {
        let rig = Rig()
        await rig.say()
        await rig.store.leave()
        let messages = await rig.cloud.messages
        XCTAssertEqual(messages.count, 1)
    }

    func testSendToChiefIntent() async {
        let rig = Rig()
        let sent = await rig.store.sendNow("Water the garden plan")
        XCTAssertTrue(sent)
        await rig.cloud.setFailing(true)
        let later = await rig.store.sendNow("And this")
        XCTAssertFalse(later)
        XCTAssertEqual(rig.store.state.outbox.count, 1)
    }

    // ─── What comes from the Macs ───

    func testTheSameChangesTwiceChangeNothing() async {
        let now = Now().date
        let world = waiting(asked("q", kind: .question, at: now - 5), now: now)
        let page = ChiefChanges(threads: Array(world.threads.values), messages: Array(world.messages.values), machines: Array(world.machines.values), deletedThreadIds: [], full: false, more: false)
        let rig = Rig()
        await rig.cloud.queue([page]); await rig.store.refresh()
        let once = rig.store.state
        await rig.cloud.queue([page, page]); await rig.store.refresh(); await rig.store.refresh()
        XCTAssertEqual(rig.store.state, once)
        XCTAssertEqual(rig.store.needsYou.map(\.id), ["t"])
        // the same tap twice is one answer
        rig.store.choose("One", for: world.messages["q"]!)
        rig.store.choose("Two", for: world.messages["q"]!)
        XCTAssertEqual(rig.store.state.outbox.count, 1)
        XCTAssertEqual(rig.store.state.messages["q.answer"]?.payload.choice, "One")
    }

    func testAWholeZoneFetchDropsWhatIsGoneButNeverWhatIsUnsent() async {
        let now = Now().date
        let rig = Rig(state: waiting(asked("q", kind: .question, at: now - 5), now: now))
        await rig.say()
        let mine = rig.store.state.outbox[0].id
        let kept = TalkThread(id: "k", title: "K", state: .done, createdAt: now, updatedAt: now)
        await rig.cloud.queue([ChiefChanges(threads: [kept], messages: [], machines: [], deletedThreadIds: [], full: true, more: true),
                               ChiefChanges(threads: [], messages: [TalkMessage(id: "k1", threadId: "k", role: .chief, kind: .result, text: "ok", createdAt: now)], machines: [], deletedThreadIds: [], full: true, more: false)])
        await rig.store.refresh()
        XCTAssertNil(rig.store.thread("t"))
        XCTAssertNotNil(rig.store.thread("k"))
        XCTAssertNotNil(rig.store.state.messages["k1"])
        XCTAssertNotNil(rig.store.state.messages[mine])
        XCTAssertEqual(rig.store.state.threads.count, 2)
    }

    func testChangesAreOnDiskBeforeTheyAreCommitted() async {
        let now = Now().date
        let rig = Rig()
        await rig.cloud.queue([ChiefChanges(threads: [TalkThread(id: "k", title: "K", createdAt: now, updatedAt: now)], messages: [], machines: [], deletedThreadIds: [], full: false, more: false)])
        await rig.store.refresh()
        XCTAssertNotNil(rig.disk.load().threads["k"])
    }

    func testPicturesAreCopiedOutOfiCloudsTemporaryFolder() async throws {
        let now = Now().date, rig = Rig()
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        try Data([1, 2, 3]).write(to: temp)
        let m = TalkMessage(id: "p", threadId: "k", role: .chief, kind: .result, text: "ok", createdAt: now, imageFile: temp)
        await rig.cloud.queue([ChiefChanges(threads: [TalkThread(id: "k", title: "K", createdAt: now, updatedAt: now)], messages: [m], machines: [], deletedThreadIds: [], full: false, more: false)])
        await rig.store.refresh()
        try FileManager.default.removeItem(at: temp)
        let file = try XCTUnwrap(rig.disk.load().messages["p"]?.imageFile)
        XCTAssertEqual(try Data(contentsOf: file), Data([1, 2, 3]))
    }

    func testArchiveAndUndoAndNewsBringsItBack() async {
        let now = Now().date
        let rig = Rig(state: waiting(asked("q", kind: .question, at: now - 5), now: now))
        let t = rig.store.thread("t")!
        rig.store.archive(t)
        XCTAssertTrue(rig.store.rows().isEmpty)
        XCTAssertEqual(rig.store.rows(archived: true).count, 1)
        XCTAssertTrue(rig.store.needsYou.isEmpty)
        rig.store.archive(t, false)
        XCTAssertEqual(rig.store.rows().count, 1)
        rig.store.archive(t)
        await rig.store.flush()
        let saved = await rig.cloud.threads
        XCTAssertEqual(saved.last?.archived, true)
        rig.pass(10)
        await rig.cloud.queue([ChiefChanges(threads: [], messages: [asked("q2", kind: .question, at: rig.now.date)], machines: [], deletedThreadIds: [], full: false, more: false)])
        await rig.store.refresh()
        XCTAssertEqual(rig.store.rows().count, 1)
    }

    // ─── Recordings ───

    func testWordsThatCantBeMadeOutKeepTheRecording() async {
        let rig = Rig()
        rig.capture.live = nil
        await rig.store.talk.start(.new); rig.pass(4); await rig.store.talk.finish()
        XCTAssertEqual(rig.store.draft(.new)?.reason, .noWords)
        XCTAssertEqual(rig.recordings.count, 1)
        await rig.store.retryWords(.new)
        XCTAssertEqual(rig.store.draft(.new)?.reason, .noWords)
        rig.capture.fromFile = .success("fix the map")
        await rig.store.retryWords(.new)
        XCTAssertEqual(rig.store.draft(.new)?.text, "fix the map")
        XCTAssertEqual(rig.recordings.count, 1)
        rig.store.sendDraft(.new)
        rig.pass(6)
        await rig.store.flush()
        XCTAssertEqual(rig.recordings, [])
    }

    func testACallKeepsWhatWasSaidAndDoesNotSendIt() async {
        let rig = Rig()
        await rig.store.talk.start(.new)
        await rig.store.talk.finish(.interrupted)
        XCTAssertEqual(rig.store.draft(.new), Draft(text: "fix the crash", audio: rig.recordings, reason: .interrupted))
        XCTAssertTrue(rig.store.state.outbox.isEmpty)
        rig.capture.live = "and the map" // talking again adds to it
        await rig.say()
        XCTAssertEqual(rig.store.draft(.new)?.text, "fix the crash and the map")
        XCTAssertEqual(rig.recordings.count, 2)
    }

    func testLeavingWhileTalkingKeepsIt() async {
        let rig = Rig()
        await rig.store.talk.start(.new)
        await rig.store.leave()
        XCTAssertEqual(rig.store.draft(.new)?.reason, .background)
        XCTAssertEqual(rig.capture.stops, 1)
    }

    func testARecordingCutOffByACrashIsFoundAgain() async {
        let first = Rig()
        await first.store.talk.start(.new)
        XCTAssertNotNil(first.disk.load().recording)
        let again = Rig(folder: first.disk.folder)
        XCTAssertEqual(again.store.draft(.new)?.reason, .recovered)
        XCTAssertEqual(again.recordings.count, 1)
        XCTAssertNil(again.store.state.recording)
    }

    func testSilenceSaysSoThenEnds() async {
        let rig = Rig()
        await rig.store.talk.start(.new)
        rig.pass(13)
        var ended = await rig.store.talk.checkSilence()
        XCTAssertFalse(ended); XCTAssertTrue(rig.store.talk.quiet)
        rig.capture.events.words("fix", "")
        XCTAssertFalse(rig.store.talk.quiet)
        rig.pass(121)
        ended = await rig.store.talk.checkSilence()
        XCTAssertTrue(ended)
        XCTAssertEqual(rig.store.draft(.new)?.reason, .silence)
    }

    func testNothingHeardAndCancel() async {
        let rig = Rig()
        rig.capture.live = ""; rig.capture.level = 0.05
        await rig.say()
        XCTAssertEqual(rig.store.talk.problem, .nothingHeard)
        XCTAssertNil(rig.store.draft(.new))
        XCTAssertEqual(rig.recordings, [])
        await rig.store.talk.start(.new)
        await rig.store.talk.cancel()
        XCTAssertEqual(rig.store.talk.phase, .idle)
        XCTAssertTrue(rig.store.state.outbox.isEmpty && rig.store.state.drafts.isEmpty)
        XCTAssertEqual(rig.recordings, [])
    }

    func testNoMicrophone() async {
        let rig = Rig()
        rig.capture.startError = CaptureError.microphoneDenied
        await rig.store.talk.start(.new)
        XCTAssertEqual(rig.store.talk.problem, .microphoneDenied)
        XCTAssertEqual(rig.store.talk.phase, .idle)
        XCTAssertNil(rig.store.state.recording)
    }

    func testTapAndHold() {
        let t = Now().date
        var r = PressRule()
        XCTAssertEqual(r.down(active: false, now: t), .start)        // tap: starts, and stays on
        XCTAssertEqual(r.up(active: true, now: t + 0.1), .none)
        XCTAssertEqual(r.down(active: true, now: t + 5), .none)      // tap again: ends
        XCTAssertEqual(r.up(active: true, now: t + 5.1), .finish)
        XCTAssertEqual(r.down(active: false, now: t + 9), .start)    // hold: ends when let go
        XCTAssertEqual(r.up(active: true, now: t + 12), .finish)
        XCTAssertEqual(r.up(active: false, now: t + 13), .none)
    }
}
