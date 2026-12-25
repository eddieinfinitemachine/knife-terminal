import XCTest
import CloudKit
@testable import KnifeKit

final class ZoneDeltaTests: XCTestCase {
    private func tab(_ name: String) -> CKRecord {
        CKRecord(recordType: "Tab", recordID: CKRecord.ID(recordName: name, zoneID: CKRecordZone.ID(zoneName: "Z", ownerName: CKCurrentUserDefaultName)))
    }

    /// Record names are reused, so across the pages of one fetch a name can be deleted then
    /// saved again, or saved then deleted. Consumers add tabs, then drop deletions: the later page must win.
    func testLaterPageWins() {
        var d = ZoneDelta()
        d.absorb([tab("tab-1")], deletions: ["tab-2", "input-x-3"])
        d.absorb([tab("tab-2")], deletions: ["tab-1"])
        XCTAssertEqual(d.tabs.map(\.id), ["tab-2"])
        XCTAssertEqual(d.deletedTabRecordNames, ["tab-1"])
    }

    /// Records already in the zone are named by these ids: the hash must never move.
    func testTabIdsPerMachine() {
        XCTAssertEqual(TabIds.base(machine: "10"), 8_740_001)
        XCTAssertEqual(TabIds.base(machine: "okras-mac-mini"), 4_410_001)
        XCTAssertEqual(TabIds.machine(of: 4_410_003, among: ["10", "okras-mac-mini"]), "okras-mac-mini")
        XCTAssertNil(TabIds.machine(of: 1, among: ["10", "okras-mac-mini"]))
    }

    /// Ids carry on across launches, so a KNIFE_TAB left in a process from an earlier launch never names a new tab.
    func testTabIdsCarryOnAcrossLaunches() {
        let base = TabIds.base(machine: "10")
        // the first launch with nothing saved starts past every id the restart-at-the-base launches used
        XCTAssertEqual(TabIds.first(saved: nil, base: base), base + 1_000)
        // later launches start where the last one stopped
        XCTAssertEqual(TabIds.first(saved: base + 4_321, base: base), base + 4_321)
        XCTAssertEqual(TabIds.first(saved: base, base: base), base)
        // a saved id from another block (the Mac was renamed) is not ours
        XCTAssertEqual(TabIds.first(saved: base + TabIds.blockSize, base: base), base + 1_000)
        XCTAssertEqual(TabIds.first(saved: base - 1, base: base), base + 1_000)
        // ids step by one and wrap inside the block, never into the next Mac's
        XCTAssertEqual(TabIds.after(base + 10, base: base), base + 11)
        let last = base + TabIds.blockSize - 1
        XCTAssertEqual(TabIds.machine(of: last, among: ["10"]), "10")
        XCTAssertEqual(TabIds.after(last, base: base), base)
    }
}
