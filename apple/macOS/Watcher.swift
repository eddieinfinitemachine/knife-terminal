import Foundation

// ─── A project's watcher: a Claude that keeps an eye on the project's other live tabs ───
// Started by a click on the project's name in the sidebar, when Settings says so. What it sees them with, and
// its first message, are Resources/knife-watch.py; this only starts it, finds it again and brings it back.

@MainActor
enum Watcher {
    /// What a click on a project's name does: true starts or shows its watcher; false (the default) opens its Chief.
    static let key = "knife.projectNameWatches"

    /// Linked where there is no space in the path: Claude's permission rules match the command as it is typed.
    private static let tool = Manifest.dir + "/bin/knife-watch"

    private static func link() {
        guard let script = Bundle.main.path(forResource: "knife-watch", ofType: "py") else { return }
        let fm = FileManager.default
        guard (try? fm.destinationOfSymbolicLink(atPath: tool)) != script else { return }
        try? fm.createDirectory(atPath: Manifest.dir + "/bin", withIntermediateDirectories: true)
        try? fm.removeItem(atPath: tool)
        try? fm.createSymbolicLink(atPath: tool, withDestinationPath: script)
    }

    /// It may run its tool and read transcripts unasked; anything else asks as usual. (A rule's absolute path
    /// starts with two slashes.) Last on the line: the flag takes a list.
    private static var allowed: String {
        " --allowedTools " + ["Bash(\(tool):*)", "Read(/\(Instance.claudeDir)/projects/**)"].map(shellQuote).joined(separator: " ")
    }

    private static let suffix = " · watcher"

    private static func fresh(_ project: String) -> String {
        ClaudeAccounts.shared.launchCommand() + " \"$(\(shellQuote(tool)) brief \(shellQuote(project)))\"" + allowed
    }

    /// The line that brings a saved watcher back: its own conversation, told to look again, since what it was waiting on ended with the app.
    static func resumed(_ cmd: String?, title: String?) -> String {
        link()
        guard let cmd, TabTier.resumedSession(in: cmd) != nil else {
            return fresh((title ?? "this project").replacingOccurrences(of: suffix, with: ""))
        }
        return cmd + " " + shellQuote("Knife Terminal was relaunched. Look again, tell me only what changed, and keep watching.") + allowed
    }

    /// Show the project's watcher, or start one at `dir`.
    static func open(_ group: TabGroupID, dir: String?, in controller: KnifeWindowController) {
        link()
        if let tab = AppModel.shared.windows.lazy.flatMap(\.tabs).first(where: { $0.opts.watches == group.key }) {
            // its Claude was quit: start it again. Not in its first seconds, when the line is typed but hasn't run.
            let quit = tab.deferredCmd == nil && tab.atPrompt && -(tab.lastActivity ?? .distantPast).timeIntervalSinceNow > 15
            AppModel.shared.reveal(tab)
            if quit { tab.lastActivity = Date(); tab.view.send(txt: fresh(group.name) + "\r") }
            return
        }
        controller.addTab(TabOptions(cwd: dir, cmd: fresh(group.name), title: group.name + suffix,
                                     restoreCmd: ClaudeAccounts.shared.launchCommand(), lastActivity: Date(), watches: group.key))
    }
}
