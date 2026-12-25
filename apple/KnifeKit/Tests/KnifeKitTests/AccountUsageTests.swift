import XCTest
@testable import KnifeKit

final class AccountUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_798_108_000)

    // trimmed from a real 2.1.358 status line payload
    func testStatusLinePayload() throws {
        let json = #"{"session_id":"s1","transcript_path":"/u/.claude/projects/-u/s1.jsonl","effort":{"level":"high"},"model":{"id":"claude-opus-5-6","display_name":"Opus 5.6"},"cost":{"total_cost_usd":2.1624,"total_duration_ms":199089,"total_api_duration_ms":136592,"total_lines_added":12,"total_lines_removed":3},"context_window":{"total_input_tokens":235773,"context_window_size":1000000,"used_percentage":59},"rate_limits":{"five_hour":{"used_percentage":35,"resets_at":1798120800},"seven_day":{"used_percentage":11,"resets_at":1798520400}}}"#
        let u = try XCTUnwrap(ChatUsage(statusLine: Data(json.utf8)))
        XCTAssertEqual(u.model, "Opus 5.6")
        XCTAssertEqual(u.cost ?? 0, 2.1624, accuracy: 0.0001)
        XCTAssertEqual(u.contextPercent ?? 0, 23.58, accuracy: 0.01) // of the real window, as the status line draws it
        XCTAssertEqual(u.fiveHour, LimitWindow("5h", used: 35, resets: Date(timeIntervalSince1970: 1_798_120_800)))
        XCTAssertEqual(u.weekly?.used, 11)
    }

    // before the first reply there are no limits and no cost; garbage is not a reading
    func testSparsePayload() throws {
        let u = try XCTUnwrap(ChatUsage(statusLine: Data(#"{"session_id":"s1","rate_limits":{}}"#.utf8)))
        XCTAssertNil(u.cost); XCTAssertNil(u.fiveHour); XCTAssertNil(u.contextPercent)
        XCTAssertNil(ChatUsage(statusLine: Data("{}".utf8)))
        XCTAssertNil(ChatUsage(statusLine: Data("nope".utf8)))
    }

    func testCodex() throws {
        let json = #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":64,"windowDurationMins":10080,"resetsAt":1798327034},"secondary":{"usedPercent":5,"windowDurationMins":300,"resetsAt":null},"planType":"pro"}}}"#
        let r = try XCTUnwrap(LimitWindow.codex(Data(json.utf8)))
        XCTAssertEqual(r.plan, "pro")
        XCTAssertEqual(r.windows.map(\.label), ["5h", "week"])
        XCTAssertEqual(r.windows.map(\.used), [5, 64])
        XCTAssertNil(LimitWindow.codex(Data(#"{"id":2,"error":{"message":"signed out"}}"#.utf8)))
        XCTAssertNil(LimitWindow.codex(Data(#"{"id":1,"result":{"userAgent":"x"}}"#.utf8)))
    }

    func testCodexToday() {
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        let line = Data(#"{"id":3,"result":{"dailyUsageBuckets":[{"startDate":"2026-12-23","tokens":92033773},{"startDate":"2026-12-24","tokens":34342422}]}}"#.utf8)
        XCTAssertEqual(LimitWindow.codexToday(line, now: now, calendar: utc), 34_342_422)
        XCTAssertNil(LimitWindow.codexToday(line, now: now.addingTimeInterval(86400), calendar: utc))
        XCTAssertNil(LimitWindow.codexToday(Data(#"{"id":3,"error":{"message":"unknown method"}}"#.utf8)))
    }

    // agy reports what is left; the panel shows what is used
    func testAgy() throws {
        let json = #"{"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.65,"reset_time":"2026-12-27T04:02:29Z"},{"id":"gemini-5h","window":"5h","remaining_fraction":0.75,"reset_time":"2026-12-24T11:17:18Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-5h","window":"5h","remaining_fraction":1}]}]}}}"#
        let w = try XCTUnwrap(LimitWindow.agy(Data(json.utf8)))
        XCTAssertEqual(w.map(\.label), ["Gemini 5h", "Gemini week", "Claude/GPT 5h"])
        XCTAssertEqual(w[0].used, 25, accuracy: 0.001)
        XCTAssertNotNil(w[0].resets)
        XCTAssertEqual(w[2].used, 0); XCTAssertNil(w[2].resets)
        XCTAssertNil(LimitWindow.agy(Data("{}".utf8)))
    }

    func testNewestReading() {
        let soon = now.addingTimeInterval(3600 * 2), later = now.addingTimeInterval(3600 * 7), past = now.addingTimeInterval(-60)
        func w(_ p: Double, _ d: Date?) -> LimitWindow { LimitWindow("5h", used: p, resets: d) }
        XCTAssertEqual(LimitWindow.newest(w(35, soon), w(34, soon), now: now)?.used, 35)   // same window: the higher
        XCTAssertEqual(LimitWindow.newest(w(90, soon), w(2, later), now: now)?.used, 2)    // one has rolled over
        XCTAssertEqual(LimitWindow.newest(w(90, past), w(0, nil), now: now)?.used, 0)      // a passed window says nothing
        XCTAssertNil(LimitWindow.newest(w(90, past), nil, now: now))
        XCTAssertEqual(LimitWindow.newest(w(40, nil), w(30, soon), now: now)?.resets, soon) // keeps the known reset
    }
}
