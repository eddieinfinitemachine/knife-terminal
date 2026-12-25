import Foundation

/// agy on the Infinite Machine HQ Mac mini in New York, for when this Mac is somewhere agy isn't offered.
/// The `agy-nyc` command (~/Code/tools/agy-nyc) makes the connection; agy itself runs in tmux on the mini,
/// on the mini's files.
///
/// Not an `Agent`: what runs in the tab is ssh, so there are no hooks, no local conversation and no debates.
/// Each tab names its own session, so the same command that starts it rejoins it when Knife restores the tab.
enum AgyNYC {
    static let command = "agy-nyc"
    static let title = "agy NYC"

    /// The menus offer it only on a Mac that has the command.
    static let available = FileManager.default.isExecutableFile(atPath: NSHomeDirectory() + "/.local/bin/" + command)

    /// The project a folder belongs to on both Macs: X for anything in ~/Code/active/X. Pure, so a menu builder can ask.
    static func project(of path: String?, home: String = NSHomeDirectory()) -> String? {
        let root = home + "/Code/active/"
        guard let path, path.hasPrefix(root),
              let name = path.dropFirst(root.count).split(separator: "/").first.map(String.init),
              name.range(of: "^[A-Za-z0-9_][A-Za-z0-9._-]*$", options: .regularExpression) != nil else { return nil }
        return name
    }

    /// A new session: in `project` on the mini, or in its home folder.
    static func launch(project: String? = nil, now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMdd-HHmmss"
        let stamp = f.string(from: now)
        guard let project else { return "\(command) -s agy-\(stamp)" }
        return "\(command) -s agy-\(project.replacingOccurrences(of: ".", with: "_"))-\(stamp) \(project)"
    }
}
