import XCTest
@testable import KnifeKit

final class TokenLedgerTests: XCTestCase {
    private var dir = ""
    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "ledger-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir + "/a/-p/s1/subagents", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: dir + "/b/-p", withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    private func reply(_ id: String, _ model: String = "claude-opus-5-6", at: String = "2026-12-24T11:00:00.000Z",
                       input: Int = 0, output: Int = 0, read: Int = 0, write: Int = 0, hour: Int = 0, extra: String = "") -> String {
        #"{"type":"assistant","timestamp":"\#(at)","message":{"id":"\#(id)","model":"\#(model)","usage":{"input_tokens":\#(input),"output_tokens":\#(output),"cache_read_input_tokens":\#(read),"cache_creation_input_tokens":\#(write),"cache_creation":{"ephemeral_1h_input_tokens":\#(hour)}\#(extra)}}}"# + "\n"
    }
    private func dollars(_ line: String) -> Double? { TokenReply(line: Data(line.utf8)).flatMap { $0.use.priced ? $0.use.dollars : nil } }

    func testPrices() throws {
        let M = 1_000_000
        XCTAssertEqual(dollars(reply("1", input: M, output: M, read: M, write: 2 * M, hour: M))!, 4 + 20 + 0.2 + 5 + 8, accuracy: 1e-9)
        XCTAssertEqual(dollars(reply("1", "claude-fable-5-2", output: M, read: M))!, 40.2, accuracy: 1e-9)
        XCTAssertEqual(dollars(reply("1", output: M, extra: #","speed":"fast""#))!, 40, accuracy: 1e-9)
        XCTAssertEqual(dollars(reply("1", output: M, extra: #","inference_geo":"us","server_tool_use":{"web_search_requests":3}"#))!, 22.03, accuracy: 1e-9)
        // Haiku 5.5 costs five times as much once the prompt, cache included, is past 100k
        XCTAssertEqual(dollars(reply("1", "claude-haiku-5-5", input: 10_000, read: 90_000))!, 0.0019, accuracy: 1e-9)
        XCTAssertEqual(dollars(reply("1", "claude-haiku-5-5", input: 10_001, read: 90_000))!, 0.0095005, accuracy: 1e-9)
        XCTAssertNil(dollars(reply("1", "claude-opus-9", output: M))) // tokens, but no made-up price
    }

    func testNames() {
        XCTAssertEqual(TokenReply.name("claude-opus-5-6"), "Opus 5.6")
        XCTAssertEqual(TokenReply.name("claude-fable-5-2[1m]"), "Fable 5.2")
        XCTAssertEqual(TokenReply.name("claude-haiku-4-5-20251001"), "Haiku 4.5")
        XCTAssertEqual(TokenReply.name("claude-fable-5"), "Fable 5")
        XCTAssertNil(TokenReply(line: Data(reply("1", "<synthetic>", output: 5).utf8)))
        XCTAssertNil(TokenReply(line: Data(#"{"type":"user","message":{"content":"\"usage\""}}"#.utf8)))
    }

    func testTodayAndChat() async throws {
        let main = dir + "/a/-p/s1.jsonl", sub = dir + "/a/-p/s1/subagents/agent-1.jsonl", other = dir + "/b/-p/s2.jsonl"
        try (reply("old", at: "2026-12-23T10:00:00.000Z", output: 1) + reply("m1", output: 5) + reply("m1", output: 50)).write(toFile: main, atomically: true, encoding: .utf8)
        try reply("s1", "claude-haiku-5-5", output: 7).write(toFile: sub, atomically: true, encoding: .utf8)
        try (reply("m1", output: 50) + reply("m2", output: 9)).write(toFile: other, atomically: true, encoding: .utf8)
        let ledger = TokenLedger(), day = ISO8601DateFormatter().date(from: "2026-12-24T00:00:00Z")!
        // files the tests write are dated now, so the day is moved for the walk only by being in the past or not
        guard Date() >= day else { throw XCTSkip("clock is before the fixture day") }
        let roots = [(id: "a", path: dir + "/a"), (id: "b", path: dir + "/b")]
        var t = await ledger.since(day, roots: roots)
        XCTAssertEqual(t["a"]?["Opus 5.6"]?.output, 50)  // the streamed copies are one reply; yesterday's isn't today
        XCTAssertEqual(t["a"]?["Haiku 5.5"]?.output, 7)
        XCTAssertEqual(t["b"]?["Opus 5.6"]?.output, 9)   // m1 was copied here, and is already counted
        let whole = await ledger.chat(main)
        XCTAssertEqual(whole["Opus 5.6"]?.output, 51)
        XCTAssertEqual(whole["Haiku 5.5"]?.output, 7)

        // it grows by half a line, then the rest; then it is rewritten shorter
        let line = reply("m3", output: 100), h = try XCTUnwrap(FileHandle(forWritingAtPath: main))
        try h.seekToEnd(); try h.write(contentsOf: Data(line.utf8.prefix(60)))
        t = await ledger.since(day, roots: roots)
        XCTAssertEqual(t["a"]?["Opus 5.6"]?.output, 50)
        try h.write(contentsOf: Data(line.utf8.dropFirst(60))); try h.close()
        t = await ledger.since(day, roots: roots)
        XCTAssertEqual(t["a"]?["Opus 5.6"]?.output, 150)
        try reply("m4", output: 3).write(toFile: main, atomically: true, encoding: .utf8)
        t = await ledger.since(day, roots: roots)
        XCTAssertEqual(t["a"]?["Opus 5.6"]?.output, 3)
    }
}
