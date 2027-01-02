import XCTest
@testable import KnifeKit

final class LinearIssueTests: XCTestCase {
    private func ids(_ s: String, skipping: [NSRange] = []) -> [String] {
        LinearRefs.find(in: s, teams: ["PLA", "ENG", "Q3"], skipping: skipping).map(\.id)
    }

    func testFindsIssuesOfRealTeamsOnly() {
        XCTAssertEqual(ids("Fixed PLA-20 and (ENG-1234). See Q3-7, UTF-8, SHA-256, GPT-5"), ["PLA-20", "ENG-1234", "Q3-7"])
        XCTAssertEqual(ids("PLA-20/PLA-21 feat/PLA-22 [PLA-23] PLA-24: done. PLA-25—next"), ["PLA-20", "PLA-21", "PLA-22", "PLA-23", "PLA-24", "PLA-25"])
        XCTAssertEqual(LinearRefs.find(in: "PLA-20", teams: []).count, 0)
    }

    func testLeavesPartsOfOtherWordsAlone() {
        XCTAssertEqual(ids("PLA-20-shared XPLA-20 my-PLA-20 PLA-20b PLA-0 PLA-020 PLA_20 pla-20 PLA- PLA"), [])
    }

    func testRangesCountUTF16AndSkipWhatIsAlreadyALink() {
        let s = "🧍 PLA-20 https://x.y/PLA-21"
        let hits = LinearRefs.find(in: s, teams: ["PLA"], skipping: [(s as NSString).range(of: "https://x.y/PLA-21")])
        XCTAssertEqual(hits.map(\.range), [NSRange(location: 3, length: 6)])
    }

    func testIssueInAnAddress() {
        func id(_ s: String) -> String? { LinearRefs.id(in: URL(string: s)!) }
        XCTAssertEqual(id("https://linear.app/acme/issue/PLA-20/some-title"), "PLA-20")
        XCTAssertEqual(id("https://linear.app/acme/issue/pla-20"), "PLA-20")
        XCTAssertNil(id("https://linear.app/acme/project/thing-20"))
        XCTAssertNil(id("https://linear.app/acme/issue"))
        XCTAssertNil(id("https://example.com/acme/issue/PLA-20"))
        XCTAssertEqual(LinearWorkspace(name: "A", urlKey: "acme", teams: []).url("PLA-20").flatMap(LinearRefs.id), "PLA-20")
    }

    func testReadsAnIssue() throws {
        let full = ###"{"data":{"issue":{"identifier":"PLA-20","title":"Share pages","description":"## Why\n\n- [ ] **Guests** can't open [the page](https://a.b)\n![x](https://i.mg)\n\nMore `code`","priorityLabel":"High","state":{"name":"In Progress","color":"#f2c94c"},"assignee":{"displayName":"sam"},"project":{"name":"Platform"}}}}"###
        XCTAssertEqual(try LinearAPI.issue(from: Data(full.utf8)),
                       LinearIssue(id: "PLA-20", title: "Share pages", state: "In Progress", stateColor: "#f2c94c", assignee: "sam", project: "Platform",
                                   priority: "High", summary: "Why Guests can't open the page More code"))
        let bare = #"{"data":{"issue":{"identifier":"PLA-21","title":"T","description":null,"priorityLabel":"No priority","state":{"name":"Todo","color":null},"assignee":null,"project":null}}}"#
        XCTAssertEqual(try LinearAPI.issue(from: Data(bare.utf8)), LinearIssue(id: "PLA-21", title: "T", state: "Todo"))
    }

    func testReadsTheWorkspace() throws {
        let s = #"{"data":{"organization":{"name":"Acme","urlKey":"acme"},"teams":{"nodes":[{"key":"PLA"},{"key":"ENG"}]}}}"#
        XCTAssertEqual(try LinearAPI.workspace(from: Data(s.utf8)), LinearWorkspace(name: "Acme", urlKey: "acme", teams: ["PLA", "ENG"]))
    }

    func testSaysWhatWentWrong() {
        func problem(_ s: String) -> LinearAPI.Problem? {
            do { _ = try LinearAPI.issue(from: Data(s.utf8)); return nil } catch { return error as? LinearAPI.Problem }
        }
        // word for word what api.linear.app answers without a good key
        XCTAssertEqual(problem(#"{"errors":[{"message":"Authentication required, not authenticated","extensions":{"type":"authentication error","code":"AUTHENTICATION_ERROR","statusCode":401,"userError":true}}]}"#), .badKey)
        XCTAssertEqual(problem(#"{"errors":[{"message":"Entity not found: Issue","extensions":{"code":"INPUT_ERROR"}}],"data":null}"#), .notFound)
        XCTAssertEqual(problem(#"{"errors":[{"message":"Rate limit exceeded","extensions":{"code":"RATELIMITED"}}]}"#), .busy)
        XCTAssertEqual(problem("<html>"), .unreadable)
    }

    func testTheKeyGoesInTheHeaderOnly() {
        let r = LinearAPI.issueRequest("PLA-20", key: "secret")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "secret")
        XCTAssertFalse(String(decoding: r.httpBody ?? Data(), as: UTF8.self).contains("secret"))
    }
}
