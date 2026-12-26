#if os(macOS)
import XCTest
@testable import KnifeKit

/// Real git, in a temporary folder: a bare "GitHub", the MacBook's checkout and the mini's.
final class ChiefGitTests: XCTestCase {
    var root = ""
    var hub: String { root + "/e/tennis.git" }
    var mbp: String { root + "/mbp" }
    var mini: String { root + "/mini" }
    var git: ChiefGit { ChiefGit(folder: root + "/knife") }

    @discardableResult func run(_ dir: String, _ args: String...) -> String {
        let out = ChiefGit.git(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"] + args, in: dir, until: Date() + 20)
        XCTAssertNotNil(out, "git \(args)")
        return (out ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func write(_ dir: String, _ text: String, _ file: String = "a") throws { try text.write(toFile: dir + "/" + file, atomically: true, encoding: .utf8) }
    func commit(_ dir: String, _ text: String) throws { try write(dir, text); run(dir, "add", "-A"); run(dir, "commit", "-qm", text) }
    func seen() -> TalkProject { ChiefGit.look(name: "tennis", path: mbp) }
    var local: ChiefLocalProject { .init(name: "tennis", path: mini, remote: hub) }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path + "/chiefgit-" + UUID().uuidString.prefix(8)
        try FileManager.default.createDirectory(atPath: hub, withIntermediateDirectories: true)
        run(hub, "init", "-q", "--bare", "-b", "main")
        run(root, "clone", "-q", hub, mbp)
        run(mbp, "checkout", "-q", "-b", "main")
        try commit(mbp, "one"); run(mbp, "push", "-q", "-u", "origin", "main")
        run(root, "clone", "-q", hub, mini)
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: root) }

    func testLook() throws {
        var p = seen()
        XCTAssertTrue(p.safeElsewhere); XCTAssertEqual(p.branch, "main"); XCTAssertEqual(p.head, run(mbp, "rev-parse", "HEAD")); XCTAssertEqual(p.remote, hub)
        try write(mbp, "new", "untracked"); p = seen(); XCTAssertEqual(p.dirty, 1); XCTAssertEqual(p.unpushed, 0)
        run(mbp, "checkout", "-q", "-b", "side"); try commit(mbp, "two"); run(mbp, "checkout", "-q", "main")
        p = seen(); XCTAssertEqual(p.dirty, 0); XCTAssertEqual(p.unpushed, 1, "a branch that isn't checked out counts"); XCTAssertFalse(p.safeElsewhere)
    }

    func testWhatCannotBeReadIsNotSafe() async throws {
        let none = ChiefGit.look(name: "x", path: root + "/nowhere"); XCTAssertEqual(none.dirty, -1); XCTAssertEqual(none.unpushed, -1)
        let late = ChiefGit.look(name: "x", path: mbp, timeout: 0); XCTAssertEqual(late.dirty, -1); XCTAssertFalse(late.safeElsewhere)
        try write(mbp + "/.git", "garbage", "HEAD")
        let broken = seen(); XCTAssertFalse(broken.safeElsewhere); XCTAssertEqual(broken.unpushed, -1)
        let few = await ChiefGit.look(at: [.init(name: "a", path: mini, remote: nil), .init(name: "b", path: root + "/no", remote: nil)])
        XCTAssertEqual(few.map(\.name), ["a", "b"]); XCTAssertEqual(few.map(\.safeElsewhere), [true, false])
        let cut = await ChiefGit.look(at: [.init(name: "a", path: mini, remote: nil)], deadline: Date()); XCTAssertTrue(cut.isEmpty)
    }

    func testRefresh() async throws {
        try commit(mbp, "two"); run(mbp, "push", "-q")
        var r = await git.refresh(local, to: seen()); XCTAssertEqual(r, .ready(path: mini))
        XCTAssertEqual(run(mini, "rev-parse", "HEAD"), run(mbp, "rev-parse", "HEAD"))

        try write(mini, "mine"); r = await git.refresh(local, to: seen()); XCTAssertEqual(r, .ownChanges)
        XCTAssertEqual(try String(contentsOfFile: mini + "/a", encoding: .utf8), "mine")
        run(mini, "checkout", "-q", "--", "a"); try commit(mini, "ahead")
        r = await git.refresh(local, to: seen()); XCTAssertEqual(r, .ownChanges, "ahead")
        try commit(mbp, "three"); run(mbp, "push", "-q")
        let was = run(mini, "rev-parse", "HEAD")
        r = await git.refresh(local, to: seen()); XCTAssertEqual(r, .ownChanges, "diverged"); XCTAssertEqual(run(mini, "rev-parse", "HEAD"), was)
    }

    func testRefreshLeavesAnotherBranchAlone() async throws {
        run(mbp, "checkout", "-q", "-b", "side"); try commit(mbp, "two"); run(mbp, "push", "-q", "-u", "origin", "side")
        guard case .ready(let path) = await git.refresh(local, to: seen()) else { return XCTFail() }
        XCTAssertNotEqual(path, mini); XCTAssertEqual((path as NSString).lastPathComponent, "tennis")
        XCTAssertEqual(run(path, "rev-parse", "HEAD"), run(mbp, "rev-parse", "HEAD")); XCTAssertEqual(run(mini, "symbolic-ref", "--short", "HEAD"), "main")
        guard case .ready(let same) = await git.refresh(local, to: seen()) else { return XCTFail() }; XCTAssertEqual(same, path)
    }

    func testRefreshRefusesWhatIsNotThere() async throws {
        try commit(mbp, "two") // reported clean, but the commit never got to GitHub
        var r = await git.refresh(local, to: seen()); XCTAssertEqual(r, .unavailable)
        run(mbp, "push", "-q"); try FileManager.default.moveItem(atPath: hub, toPath: hub + ".gone")
        r = await git.refresh(local, to: seen()); XCTAssertEqual(r, .unavailable)
    }

    func testCloneWhenTheMiniHasNoCopy() async throws {
        let r = await git.refresh(nil, to: seen()); XCTAssertEqual(r, .ready(path: root + "/knife/projects/tennis"))
    }

    func testFromGitHubLeavesOwnChanges() async throws {
        try write(mini, "mine")
        let path = await git.fromGitHub(local, name: "tennis", remote: hub, branch: "never-pushed")
        XCTAssertEqual(run(try XCTUnwrap(path), "rev-parse", "HEAD"), run(mbp, "rev-parse", "HEAD"))
        XCTAssertEqual(try String(contentsOfFile: mini + "/a", encoding: .utf8), "mine")
    }

    func testKey() {
        for r in ["git@github.com:E/Tennis.git", "https://github.com/e/tennis", "ssh://git@github.com/e/tennis.git/", "git@github-work:e/tennis"] { XCTAssertEqual(ChiefGit.key(r), "e/tennis") }
    }
}
#endif
