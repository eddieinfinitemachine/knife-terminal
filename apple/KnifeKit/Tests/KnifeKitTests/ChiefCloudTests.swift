import XCTest
@testable import KnifeKit

final class ChiefCloudTests: XCTestCase {
    let at = Date(timeIntervalSince1970: 1_800_000_000)
    func client(_ role: String, _ zone: FakeZone) -> FakeChiefCloud { FakeChiefCloud(zone: zone, role: role) }
    func request(_ id: String = "r1", _ thread: String = "t1") -> TalkMessage {
        TalkMessage(id: id, threadId: thread, role: .you, kind: .request, text: "fix it", createdAt: at)
    }

    func testRoundTripAndTokens() async throws {
        let zone = FakeZone(), phone = client("ios", zone), mac = client("mac", zone)
        try await phone.prepare()
        var m = request(); m.payload.projectPath = "/p"; m.replyTo = "q"
        let t = TalkThread(id: "t1", title: "Fix it", lastLine: "fix it", createdAt: at, updatedAt: at)
        try await phone.save(thread: t); try await phone.save(message: m)
        let first = try await mac.changes()
        XCTAssertTrue(first.full); XCTAssertEqual(first.threads, [t]); XCTAssertEqual(first.messages, [m])
        // not committed: the same page again
        let again = try await mac.changes()
        XCTAssertEqual(again.messages, [m])
        await mac.commit(again)
        let after = try await mac.changes()
        XCTAssertFalse(after.full); XCTAssertTrue(after.messages.isEmpty)
    }

    func testPages() async throws {
        let zone = FakeZone(), phone = client("ios", zone), mac = client("mac", zone)
        zone.pageSize = 2
        for i in 0..<5 { try await phone.save(message: request("r\(i)")) }
        var got: [String] = [], fulls: [Bool] = [], more = true
        while more { let c = try await mac.changes(); await mac.commit(c); got += c.messages.map(\.id); fulls.append(c.full); more = c.more }
        XCTAssertEqual(got, ["r0", "r1", "r2", "r3", "r4"]); XCTAssertEqual(fulls, [true, false, false])
    }

    func testTwoMacsOneWinner() async throws {
        let zone = FakeZone(), phone = client("ios", zone)
        for round in 0..<40 {
            let m = request("r\(round)")
            try await phone.save(message: m)
            let macs = (0..<4).map { (client("mac", zone), "mac\($0)") }
            let won = try await withThrowingTaskGroup(of: String?.self) { g in
                for (c, name) in macs { g.addTask { try await c.claim(message: m, machine: name) ? name : nil } }
                return try await g.reduce(into: [String]()) { if let w = $1 { $0.append(w) } }
            }
            XCTAssertEqual(won.count, 1)
            let mine = try await client("mac", zone).claim(message: m, machine: won[0])
            XCTAssertTrue(mine, "claiming again what is already ours")
        }
    }

    /// Read as unclaimed, then someone else gets in before the save: the if-unchanged save has to notice.
    func testClaimLosesARaceBetweenReadAndSave() async throws {
        let zone = FakeZone(), a = client("mac", zone), b = client("mac", zone)
        let m = request()
        try await a.save(message: m)
        zone.beforeSave = { r in
            guard r[string: "claimedBy"] == "a" else { return }
            zone.beforeSave = nil
            _ = try? await b.claim(message: m, machine: "b")
        }
        let got = try await a.claim(message: m, machine: "a")
        XCTAssertFalse(got)
    }

    func testReleaseOnlyOnesOwnClaimAndGoneMessages() async throws {
        let zone = FakeZone(), mac = client("mac", zone)
        var m = request()
        try await mac.save(message: m)
        _ = try await mac.claim(message: m, machine: "a")
        m.claimedBy = "b"; try await mac.releaseClaim(message: m)
        let stillA = try await mac.claim(message: m, machine: "c"); XCTAssertFalse(stillA)
        m.claimedBy = "a"; try await mac.releaseClaim(message: m)
        let c = try await mac.claim(message: m, machine: "c"); XCTAssertTrue(c)
        let gone = try await mac.claim(message: request("nope"), machine: "a"); XCTAssertFalse(gone)
        XCTAssertEqual(zone.names("msg-"), ["msg-r1"])
    }

    func testAPhoneRetryDoesNotUndoAClaimOrAThread() async throws {
        let zone = FakeZone(), phone = client("ios", zone), mac = client("mac", zone)
        let m = request(); var t = TalkThread(id: "t1", title: "fix it", createdAt: at, updatedAt: at)
        try await phone.save(thread: t); try await phone.save(message: m)
        _ = try await mac.claim(message: m, machine: "a")
        var worked = t; worked.state = .done; worked.machine = "a"; worked.title = "Fix the crash"; worked.lastLine = "Fixed"
        try await mac.save(thread: worked)
        t.archived = true
        try await phone.save(message: m); try await phone.save(thread: t)
        let all = try await phone.everything()
        XCTAssertEqual(all.messages.map(\.claimedBy), ["a"])
        XCTAssertEqual(all.threads.first?.state, .done); XCTAssertEqual(all.threads.first?.title, "Fix the crash")
        XCTAssertEqual(all.threads.first?.archived, true)
        // and the Mac, which never heard it was archived, doesn't bring it back; nil clears a lease
        worked.leaseUntil = at; try await mac.save(thread: worked)
        worked.leaseUntil = nil; try await mac.save(thread: worked)
        let last = try await phone.everything()
        XCTAssertEqual(last.threads.first?.archived, true); XCTAssertNil(last.threads.first?.leaseUntil)
    }

    func testAlertsPushOncePerEvent() async throws {
        let zone = FakeZone(), mac = client("mac", zone)
        var t = TalkThread(id: "t1", title: "Fix it", updatedAt: at)
        for _ in 0..<3 { try await mac.postAlert(thread: t, kind: .done, text: "Fixed") }
        XCTAssertEqual(zone.pushes.count, 1); XCTAssertEqual(zone.pushes[0].title, "Fix it")
        t.updatedAt = at.addingTimeInterval(1)
        try await mac.postAlert(thread: t, kind: .done, text: "Fixed")
        XCTAssertEqual(zone.pushes.count, 2)
    }

    func testLenientDecoding() async throws {
        let zone = FakeZone(), mac = client("mac", zone)
        var t = ChiefRecord(type: "ChiefThread", name: "thread-x"); t[string: "state"] = "daydreaming"
        var m = ChiefRecord(type: "ChiefMessage", name: "msg-y"); m[string: "threadId"] = "x"; m[string: "role"] = "you"; m[string: "kind"] = "hum"; m[string: "payload"] = "{nope"
        var who = ChiefRecord(type: "ChiefMessage", name: "msg-z"); who[string: "role"] = "robot"; who[string: "kind"] = "request"
        var c = ChiefRecord(type: "ChiefMachine", name: "machine-mbp"); c[string: "role"] = "boss"
        c[string: "projects"] = #"[{"name":"a","path":"/a","remote":"r"},{"nonsense":1},{"path":"/b","remote":"r","dirty":0,"unpushed":0,"future":true}]"#
        for r in [t, m, who, c, ChiefRecord(type: "ChiefDream", name: "dream-1")] { zone.plant(r) }
        let all = try await mac.changes()
        XCTAssertEqual(all.threads.map(\.state), [.working])
        XCTAssertEqual(all.messages.map(\.kind), [.notice, .request]); XCTAssertEqual(all.messages[1].role, .chief)
        XCTAssertEqual(all.messages[0].payload, TalkPayload())
        XCTAssertEqual(all.machines[0].role, .off)
        XCTAssertEqual(all.machines[0].projects.map(\.name), ["a", "b"])
        XCTAssertEqual(all.machines[0].projects.map(\.safeElsewhere), [false, true], "a missing count is not a zero")
    }

    func testTokenExpiryStartsOver() async throws {
        let zone = FakeZone(), mac = client("mac", zone)
        try await mac.save(message: request("r1")); await mac.commit(try await mac.changes())
        try await mac.save(message: request("r2")); await mac.commit(try await mac.changes())
        zone.expireTokens()
        let c = try await mac.changes()
        XCTAssertTrue(c.full); XCTAssertEqual(c.messages.map(\.id), ["r1", "r2"])
        await mac.commit(c)
        let next = try await mac.changes(); XCTAssertFalse(next.full)
    }

    func testZoneGone() async throws {
        let zone = FakeZone(), mac = client("mac", zone)
        try await mac.save(message: request("r1")); await mac.commit(try await mac.changes())
        zone.wipe()
        let c = try await mac.changes()
        XCTAssertTrue(c.full); XCTAssertTrue(c.messages.isEmpty)
        zone.wipe()
        try await mac.save(message: request("r2")) // a save makes it again too
        XCTAssertEqual(zone.names("msg-"), ["msg-r2"])
    }

    func testBusyIsWaitedForAndOfflineIsNot() async throws {
        let zone = FakeZone(), mac = client("mac", zone)
        try await mac.prepare()
        zone.fail("save", .retryLater(1), times: 2)
        try await mac.save(message: request("r1"))
        XCTAssertEqual(zone.calls.filter { $0 == "save" }.count, 3)
        zone.fail("save", .offline)
        do { try await mac.save(message: request("r2")); XCTFail() } catch { XCTAssertEqual(error as? ChiefCloudError, .offline) }
        zone.fail("save", .retryLater(600))
        do { try await mac.save(message: request("r3")); XCTFail() } catch {}
        let before = zone.calls.count
        do { _ = try await mac.changes(); XCTFail("asked although iCloud said 10 minutes") } catch {}
        XCTAssertEqual(zone.calls.count, before)
    }

    func testDeleteTakesEverythingInBatches() async throws {
        let zone = FakeZone(), mac = client("mac", zone)
        try await mac.save(thread: TalkThread(id: "t1", title: "a")); try await mac.save(thread: TalkThread(id: "t2", title: "b"))
        for i in 0..<450 { try await mac.save(message: request("m\(i)")) }
        try await mac.save(message: request("other", "t2"))
        try await mac.postAlert(thread: TalkThread(id: "t1", title: "a"), kind: .done, text: "x")
        await mac.commit(try await mac.changes())
        try await mac.delete(threadId: "t1") // FakeZone refuses more than 400 at a time
        XCTAssertEqual(zone.names(""), ["msg-other", "thread-t2"])
        var gone: [String] = [], more = true
        while more { let c = try await mac.changes(); await mac.commit(c); gone += c.deletedThreadIds; more = c.more }
        XCTAssertEqual(gone, ["t1"])
    }

    func testSubscriptionsLiveNextToKnifes() async throws {
        let zone = FakeZone(), phone = client("ios", zone), mac = client("mac", zone)
        zone.strictTypes = true // no ChiefAlert was ever saved
        try await phone.prepare(); try await mac.prepare(); try await mac.prepare()
        try await phone.setPushAlerts(true)
        XCTAssertEqual(Set(zone.subscriptions.keys), ["knife-db-mac", "chief-db-ios", "chief-db-mac", "chief-alerts"])
        XCTAssertTrue(zone.pushes.isEmpty); XCTAssertTrue(zone.names("alert").isEmpty)
        XCTAssertEqual(zone.subscriptions["chief-alerts"], .alerts(id: "chief-alerts", sound: false))
        try await phone.setPushAlerts(false)
        XCTAssertNil(zone.subscriptions["chief-alerts"])
    }

    func testImage() async throws {
        let zone = FakeZone(), mac = client("mac", zone), phone = client("ios", zone)
        let f = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4, 5, 6, 7, 8, 9]).write(to: f)
        var m = request(UUID().uuidString); m.imageFile = f
        try await mac.save(message: m)
        let got = try await phone.changes().messages[0].imageFile
        XCTAssertEqual(got?.pathExtension, "png"); XCTAssertNotEqual(got, f)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(got)).count, 13)
        try FileManager.default.removeItem(at: XCTUnwrap(got))
        try FileManager.default.removeItem(at: f)
        try await mac.save(message: m) // the file is gone by now: the words still go
    }

    /// The fake that plays both sides (demo mode) writes what it is given.
    func testOneClientFakeMayWriteAnything() async throws {
        let c = FakeChiefCloud()
        var t = TalkThread(id: "t1", title: "a"); try await c.save(thread: t)
        t.state = .needsYou; try await c.save(thread: t)
        var m = request(); m.claimedBy = "mbp"; try await c.save(message: m)
        let got = try await c.changes()
        XCTAssertEqual(got.threads.first?.state, .needsYou); XCTAssertEqual(got.messages.first?.claimedBy, "mbp")
    }
}
