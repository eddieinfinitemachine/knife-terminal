/// The tabs a window has shown, in the order you went to them, for View › Back and Forward
/// (⌘[ / ⌘]) — a browser's history over tab ids. KnifeWindowController records every
/// `activate`; stepping lands on an entry, and activating it there records nothing, since a
/// visit equal to the current entry is dropped. Pure, so a swiftc script can test it.
struct TabHistory {
    private(set) var visits: [Int] = []
    private(set) var index = -1          // the current entry; -1 before the first visit
    static let cap = 100

    /// A tab was shown. Going somewhere new after going back drops the entries ahead.
    mutating func visit(_ id: Int) {
        if visits.indices.contains(index), visits[index] == id { return }
        visits.removeSubrange((index + 1)...)
        visits.append(id)
        if visits.count > Self.cap { visits.removeFirst(visits.count - Self.cap) }
        index = visits.count - 1
    }

    /// Where a step back (-1) or forward (+1) lands: the nearest entry that way whose tab is
    /// still open and isn't the one showing. nil when there's none.
    func target(_ dir: Int, current: Int?, isOpen: (Int) -> Bool) -> Int? {
        var i = index + dir
        while visits.indices.contains(i) {
            if visits[i] != current, isOpen(visits[i]) { return i }
            i += dir
        }
        return nil
    }

    /// Take the step: the tab id to show, the history now standing on it.
    mutating func step(_ dir: Int, current: Int?, isOpen: (Int) -> Bool) -> Int? {
        guard let i = target(dir, current: current, isOpen: isOpen) else { return nil }
        index = i
        return visits[i]
    }
}
