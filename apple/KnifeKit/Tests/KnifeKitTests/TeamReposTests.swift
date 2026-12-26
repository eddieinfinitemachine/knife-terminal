import XCTest
@testable import KnifeKit

final class TeamReposTests: XCTestCase {
    func testFolderName() {
        XCTAssertEqual(ProjectName.folder("  My CRM! "), "My-CRM")
        XCTAssertEqual(ProjectName.folder("ride.log_2"), "ride.log_2")
        XCTAssertEqual(ProjectName.folder("Café orders"), "Cafe-orders")
        // never a path out of the projects folder, a hidden folder or a flag
        XCTAssertEqual(ProjectName.folder("../../etc"), "etc")
        XCTAssertEqual(ProjectName.folder("--help"), "help")
        XCTAssertNil(ProjectName.folder(".."))
        XCTAssertNil(ProjectName.folder(" / "))
        XCTAssertEqual(ProjectName.folder(String(repeating: "a", count: 300))?.count, 100)
    }

    func testPageAndMerge() throws {
        let a = try XCTUnwrap(TeamRepo.page(#"[{"id":1,"full_name":"Team/crm","description":null,"pushed_at":"2026-12-26T02:00:31Z","archived":false},{"full_name":"Team/old","pushed_at":"2026-12-27T00:00:00Z","archived":true}]"#))
        let b = [TeamRepo(fullName: "ed/raise", pushedAt: "2026-12-26T05:00:00Z"), TeamRepo(fullName: "team/CRM"), TeamRepo(fullName: "ed/empty")]
        XCTAssertEqual(TeamRepo.merged([a, b]).map(\.fullName), ["ed/raise", "Team/crm", "ed/empty"])
        XCTAssertNil(TeamRepo.page(#"{"message":"Bad credentials"}"#))
        XCTAssertEqual(TeamRepo.page("[]"), [])
    }

    func testTeamOrgs() {
        XCTAssertEqual(TeamRepo.teamOrgs(["Infinite-Machine", "old-job"], trusted: ["someone", "infinite-machine"]), ["Infinite-Machine"])
        XCTAssertEqual(TeamRepo.teamOrgs(["a", "b"], trusted: []), ["a", "b"])
    }

    func testMatching() {
        let repos = [TeamRepo(fullName: "t/web", description: "replaces the crm page"), TeamRepo(fullName: "t/infinite-machine-crm"),
                     TeamRepo(fullName: "t/crm-backend"), TeamRepo(fullName: "t/quad")]
        XCTAssertEqual(TeamRepo.matching("crm", in: repos).map(\.name), ["crm-backend", "infinite-machine-crm", "web"])
        XCTAssertEqual(TeamRepo.matching("CRM machine", in: repos).map(\.name), ["infinite-machine-crm"])
        XCTAssertEqual(TeamRepo.matching("  ", in: repos).count, 4)
        XCTAssertEqual(TeamRepo.matching("zzz", in: repos), [])
    }

    func testTyped() {
        for t in ["Team/crm", "https://github.com/Team/crm", "https://github.com/Team/crm.git", "git@github.com:Team/crm.git",
                  "github.com/Team/crm/tree/main/src", "https://github.com/Team/crm?tab=readme", " Team/crm "] {
            XCTAssertEqual(TeamRepo.typed(t)?.fullName, "Team/crm", t)
        }
        for t in ["crm", "", "a/b/c", "Team/crm; rm -rf ~", "-x/crm", "Team/..", "https://gitlab.com/Team/crm", "Team/$(id)"] {
            XCTAssertNil(TeamRepo.typed(t), t)
        }
    }
}
