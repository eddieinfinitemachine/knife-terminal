import Foundation
import Testing
@testable import KnifeKit

@Suite struct TabOrganizerTests {
    typealias G = TabOrganizer.Group

    @Test func readsFencedReply() {
        let out = "Here:\n```json\n{\"folders\":[{\"name\":\" Supplier  pages \",\"tabs\":[1,\"2\"]}]}\n```"
        #expect(TabOrganizer.parse(out, ids: [1, 2, 3], existing: []) == [G(name: "Supplier pages", ids: [1, 2])])
    }

    @Test func dropsUnknownRepeatedAndLoneTabs() {
        let out = #"{"folders":[{"name":"A","tabs":[1,2,99]},{"name":"B","tabs":[2,3]},{"name":"C","tabs":[4,5]}]}"#
        // 99 isn't a tab, 2 is already in A, which leaves B with one
        #expect(TabOrganizer.parse(out, ids: [1, 2, 3, 4, 5], existing: []) == [G(name: "A", ids: [1, 2]), G(name: "C", ids: [4, 5])])
    }

    @Test func existingFolderKeepsItsNameAndTakesOne() {
        let out = #"{"folders":[{"name":"EMAIL","tabs":[1]},{"name":"Email","tabs":[2]}]}"#
        #expect(TabOrganizer.parse(out, ids: [1, 2], existing: ["Email"]) == [G(name: "Email", ids: [1, 2])])
    }

    @Test func limitCountsExisting() {
        let many = (0..<9).map { #"{"name":"F\#($0)","tabs":[\#($0 * 2),\#($0 * 2 + 1)]}"# }.joined(separator: ",")
        #expect(TabOrganizer.parse("{\"folders\":[\(many)]}", ids: Array(0..<18), existing: ["X", "Y"])?.count == TabOrganizer.maxFolders - 2)
    }

    @Test func unusable() {
        #expect(TabOrganizer.parse("Sorry, I can't.", ids: [1], existing: []) == nil)
        #expect(TabOrganizer.parse("{\"recap\":1}", ids: [1], existing: []) == nil)
    }

    @Test func promptIsJSON() throws {
        let p = TabOrganizer.prompt([.init(id: 1, project: "web", name: "fix \"the\"\nfooter", lastRequest: String(repeating: "a", count: 500))],
                                    folders: [("Email", ["Bob"])])
        let j = try #require(try JSONSerialization.jsonObject(with: Data(p.utf8)) as? [String: Any])
        let row = try #require((j["tabs"] as? [[String: Any]])?.first)
        #expect(row["name"] as? String == "fix \"the\" footer")
        #expect((row["last_request"] as? String)?.count == 200)
        #expect((j["existing_folders"] as? [[String: Any]])?.first?["name"] as? String == "Email")
    }
}
