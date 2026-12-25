#if os(macOS)
import Foundation

// ─── How fresh a project is, and getting it from GitHub ───
// Reading never touches a repo someone is working in (no index refresh, no locks), never asks for a password, and
// gives up after a while. What can't be read counts as not safe: -1, never 0.

/// A project as this Mac has it.
public struct ChiefLocalProject: Sendable, Equatable {
    public var name: String
    public var path: String
    public var remote: String?
    public init(name: String, path: String, remote: String?) { self.name = name; self.path = path; self.remote = remote }
}

public protocol ChiefGitWork: Sendable {
    /// Bring `local` to what the main Mac last pushed (`view`). Only a clean checkout is touched, and only forwards.
    func refresh(_ local: ChiefLocalProject?, to view: TalkProject) async -> ChiefGit.Refresh
    /// GitHub's version of a project in a folder of its own, so this Mac's checkout stays as it is. nil: couldn't get it.
    func fromGitHub(_ local: ChiefLocalProject?, name: String, remote: String, branch: String?) async -> String?
}

public struct ChiefGit: ChiefGitWork {
    public enum Refresh: Equatable, Sendable {
        case ready(path: String)
        case ownChanges            // this Mac's copy has work of its own
        case unavailable           // couldn't fetch, or what the main Mac has isn't there
    }

    /// Where copies from GitHub go: ~/.knife. `projects/` is where Knife already clones what a Mac doesn't have.
    let folder: String
    public init(folder: String = NSHomeDirectory() + "/.knife") { self.folder = folder }

    /// owner/repo, whatever the URL form (https, ssh, a host alias, with or without .git).
    public static func key(_ remote: String) -> String {
        var r = remote.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while r.hasSuffix("/") { r.removeLast() }
        if r.hasSuffix(".git") { r.removeLast(4) }
        return r.replacingOccurrences(of: ":", with: "/").split(separator: "/").suffix(2).joined(separator: "/")
    }

    // ─── Freshness (the main Mac) ───

    public static func look(name: String, path: String, timeout: TimeInterval = 10, now: Date = Date()) -> TalkProject {
        let until = Date().addingTimeInterval(timeout)
        var p = TalkProject(name: name, path: path, remote: nil, branch: nil, head: nil, dirty: -1, unpushed: -1, checkedAt: now)
        guard FileManager.default.fileExists(atPath: path + "/.git") else { return p }
        func run(_ args: String...) -> String? { git(args, in: path, until: until) }
        p.remote = run("config", "--get", "remote.origin.url")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.remote?.isEmpty == true { p.remote = nil }
        if let status = run("status", "--porcelain=v2", "--branch") {
            var dirty = 0
            for line in status.split(separator: "\n") {
                if line.hasPrefix("# branch.oid "), !line.hasSuffix("(initial)") { p.head = String(line.dropFirst(13)) }
                else if line.hasPrefix("# branch.head "), !line.hasSuffix("(detached)") { p.branch = String(line.dropFirst(14)) }
                else if !line.hasPrefix("#") { dirty += 1 }
            }
            p.dirty = dirty
        }
        // every local branch and a detached HEAD, less whatever any remote has
        if let n = run("rev-list", "--count", "HEAD", "--branches", "--not", "--remotes") {
            p.unpushed = Int(n.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
        }
        return p
    }

    /// The first `limit` of `projects`, four at a time, in their order. With a `deadline`, what wasn't done by then is left out.
    public static func look(at projects: [ChiefLocalProject], limit: Int = 60, timeout: TimeInterval = 10, deadline: Date = .distantFuture) async -> [TalkProject] {
        let some = Array(projects.prefix(limit))
        return await withTaskGroup(of: (Int, TalkProject)?.self) { group in
            var next = 0, out: [Int: TalkProject] = [:]
            func add() {
                guard next < some.count else { return }
                let i = next, p = some[i]; next += 1
                group.addTask {
                    let left = min(timeout, deadline.timeIntervalSinceNow)
                    guard left > 0.1 else { return nil }
                    let seen = await offThread { look(name: p.name, path: p.path, timeout: left) }
                    return deadline.timeIntervalSinceNow > 0 ? (i, seen) : nil
                }
            }
            for _ in 0..<4 { add() }
            for await r in group { if let r { out[r.0] = r.1 }; add() }
            return out.sorted { $0.key < $1.key }.map(\.value)
        }
    }

    // ─── From GitHub (the backup) ───

    public func refresh(_ local: ChiefLocalProject?, to view: TalkProject) async -> Refresh {
        guard let remote = view.remote, let branch = view.branch, let head = view.head else { return .unavailable }
        return await Self.offThread {
            guard let at = local?.path ?? clone(remote) else { return .unavailable }
            let until = Date().addingTimeInterval(120)
            func run(_ args: String...) -> String? { Self.git(args, in: at, until: until) }
            guard let status = run("status", "--porcelain") else { return .unavailable }
            guard status.isEmpty else { return .ownChanges }
            guard run("fetch", "--quiet", "origin") != nil, run("rev-parse", "--verify", "--quiet", "origin/\(branch)") != nil,
                  run("merge-base", "--is-ancestor", head, "origin/\(branch)") != nil else { return .unavailable }
            guard run("symbolic-ref", "--short", "-q", "HEAD")?.trimmingCharacters(in: .whitespacesAndNewlines) == branch else {
                // on another branch here: leave it there
                return copy(of: at, name: view.name, at: "origin/\(branch)").map { .ready(path: $0) } ?? .unavailable
            }
            guard run("merge", "--ff-only", "--quiet", "origin/\(branch)") != nil,
                  run("rev-list", "--count", "origin/\(branch)..HEAD")?.trimmingCharacters(in: .whitespacesAndNewlines) == "0" else { return .ownChanges }
            return .ready(path: at)
        }
    }

    public func fromGitHub(_ local: ChiefLocalProject?, name: String, remote: String, branch: String?) async -> String? {
        await Self.offThread {
            guard let at = local?.path ?? clone(remote) else { return nil }
            let until = Date().addingTimeInterval(120)
            func run(_ args: String...) -> String? { Self.git(args, in: at, until: until) }
            guard run("fetch", "--quiet", "origin") != nil else { return nil }
            // a branch the main Mac never pushed isn't there: then the repo's main one
            for ref in [branch.map { "origin/" + $0 }, "origin/HEAD", "origin/main", "origin/master"].compactMap({ $0 })
            where run("rev-parse", "--verify", "--quiet", ref + "^{commit}") != nil {
                return copy(of: at, name: name, at: ref)
            }
            return nil
        }
    }

    /// A worktree at `ref`, detached, in ~/.knife/github/<commit>/<name>.
    private func copy(of repo: String, name: String, at ref: String) -> String? {
        let until = Date().addingTimeInterval(120)
        guard let sha = Self.git(["rev-parse", ref + "^{commit}"], in: repo, until: until)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let safe = name.replacingOccurrences(of: "/", with: "-")
        // at this commit, and not one an earlier job left something in
        for n in 0..<50 {
            let to = "\(folder)/github/\(sha.prefix(10))\(n == 0 ? "" : "-\(n)")/\(safe)"
            if FileManager.default.fileExists(atPath: to) {
                if Self.git(["rev-parse", "HEAD"], in: to, until: until)?.hasPrefix(sha) == true,
                   Self.git(["status", "--porcelain"], in: to, until: until) == "",
                   Self.git(["config", "--get", "remote.origin.url"], in: to, until: until) == Self.git(["config", "--get", "remote.origin.url"], in: repo, until: until) { return to }
                continue
            }
            try? FileManager.default.createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            return Self.git(["worktree", "add", "--quiet", "--detach", to, sha], in: repo, until: until) != nil ? to : nil
        }
        return nil
    }

    /// The repo in ~/.knife/projects, cloned if it isn't there (as opening a project from another Mac does).
    private func clone(_ remote: String) -> String? {
        let name = Self.key(remote).split(separator: "/").last.map(String.init) ?? "repo"
        let dir = folder + "/projects", to = dir + "/" + name, until = Date().addingTimeInterval(180)
        if FileManager.default.fileExists(atPath: to) {
            let has = Self.git(["config", "--get", "remote.origin.url"], in: to, until: until)
            return has.map(Self.key) == Self.key(remote) ? to : nil
        }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return Self.git(["clone", "--quiet", remote, to], in: dir, until: until) != nil ? to : nil
    }

    // ─── git ───

    private static func offThread<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in DispatchQueue.global(qos: .utility).async { c.resume(returning: body()) } }
    }

    /// stdout, or nil when it failed or ran past `until`. Blocks.
    static func git(_ args: [String], in dir: String, until: Date) -> String? {
        let left = until.timeIntervalSinceNow
        guard left > 0 else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        p.qualityOfService = .utility // not .background: on a busy Mac that starves until it times out, and clean repos read as unsafe
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"      // status must not take the index lock of a repo an agent is committing in
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes -o ConnectTimeout=10"
        // a Finder-launched app has no Homebrew on its PATH, and gh is the credential helper
        env["PATH"] = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin") + ":/opt/homebrew/bin:/usr/local/bin"
        p.environment = env
        p.standardInput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        let pipe = Pipe(); p.standardOutput = pipe
        final class Box: @unchecked Sendable { var data = Data() }
        let box = Box(), done = DispatchSemaphore(value: 0)
        guard (try? p.run()) != nil else { return nil }
        Thread.detachNewThread { box.data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); done.signal() }
        guard done.wait(timeout: .now() + left) == .success else {
            p.terminate()
            if done.wait(timeout: .now() + 2) == .timedOut { kill(p.processIdentifier, SIGKILL) }
            return nil
        }
        return p.terminationStatus == 0 ? String(decoding: box.data, as: UTF8.self) : nil
    }
}
#endif
