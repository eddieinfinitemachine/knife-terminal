import Foundation

// ─── Folders of tabs: the sidebar's groups you make yourself, above active and dormant ───
// A folder holds tabs of any project. Which folder a tab is in is on the tab (TabOptions.folder, saved in
// session.json); the folders themselves, in the order they're drawn, are here. A folder goes when its last
// tab leaves it. Foundation only, so a plain swiftc script can test it (tab-groups-check.sh).

struct TabFolder: Codable, Equatable {
    let id: String
    var name: String

    /// Its group in the tab list; the key is also what its color and fold are saved under.
    var group: TabGroupID { TabGroupID(key: Self.prefix + id, name: name) }

    static let prefix = "folder:"
    /// The folder a group in the tab list is, nil for a repo's or a plain directory's.
    static func id(of group: TabGroupID) -> String? {
        group.key.hasPrefix(prefix) ? String(group.key.dropFirst(prefix.count)) : nil
    }
}

struct TabFolderList: Equatable {
    var folders: [TabFolder] = []

    subscript(id: String?) -> TabFolder? { id.flatMap { id in folders.first { $0.id == id } } }

    /// The folder of that name (any case), made at the end if there is none; nil for a blank name.
    mutating func named(_ raw: String) -> TabFolder? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if let f = folders.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return f }
        let f = TabFolder(id: UUID().uuidString, name: name)
        folders.append(f)
        return f
    }

    mutating func rename(_ id: String, to raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[i].name = name
    }

    func canMove(_ id: String, by step: Int) -> Bool {
        folders.firstIndex { $0.id == id }.map { folders.indices.contains($0 + step) } ?? false
    }

    mutating func move(_ id: String, by step: Int) {
        guard canMove(id, by: step), let i = folders.firstIndex(where: { $0.id == id }) else { return }
        folders.swapAt(i, i + step)
    }

    /// Only the folders some tab is in.
    mutating func prune(used: Set<String>) { folders.removeAll { !used.contains($0.id) } }
}

@MainActor
enum TabFolders {
    static let key = "knife.tabFolders"
    /// Tests and `--qa` turn this off: nothing is written to the app's settings.
    static var saves = true

    static var list: TabFolderList = .init(folders: UserDefaults.standard.data(forKey: key)
        .flatMap { try? JSONDecoder().decode([TabFolder].self, from: $0) } ?? []) {
        didSet {
            guard saves, list != oldValue, let d = try? JSONEncoder().encode(list.folders) else { return }
            UserDefaults.standard.set(d, forKey: key)
        }
    }
}
