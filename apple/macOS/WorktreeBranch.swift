import Foundation

// The branch a git worktree has checked out, for the zach style's chat header ("REPO · BRANCH").
// Plain-text reads only — no git process (tasks/lessons.md: nothing that spawns may sit behind a
// view). Foundation only, so a plain swiftc script can compile it to test it.

enum WorktreeBranch {
    /// The branch checked out in the linked worktree `path` is in: its `.git` is a file
    /// ("gitdir: …") whose folder's HEAD reads "ref: refs/heads/<branch>". nil for a main checkout
    /// (`.git` is a folder), a detached HEAD, or no repo at all.
    static func of(_ path: String) -> String? {
        let fm = FileManager.default
        var dir = (path as NSString).standardizingPath
        for _ in 0..<40 {
            let dotGit = dir + "/.git"
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit, isDirectory: &isDir) {
                guard !isDir.boolValue,
                      let file = try? String(contentsOfFile: dotGit, encoding: .utf8),
                      let line = file.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
                let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                let gitdir = ((raw.hasPrefix("/") ? raw : dir + "/" + raw) as NSString).standardizingPath
                guard let head = try? String(contentsOfFile: gitdir + "/HEAD", encoding: .utf8) else { return nil }
                return branch(inHead: head)
            }
            let up = (dir as NSString).deletingLastPathComponent
            if up == dir || up.isEmpty { return nil }
            dir = up
        }
        return nil
    }

    /// "ref: refs/heads/feature/x" → "feature/x"; a detached HEAD (a bare hash) → nil.
    static func branch(inHead text: String) -> String? {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("ref:") else { return nil }
        let ref = line.dropFirst("ref:".count).trimmingCharacters(in: .whitespaces)
        let prefix = "refs/heads/"
        return ref.hasPrefix(prefix) && ref.count > prefix.count ? String(ref.dropFirst(prefix.count)) : nil
    }
}
